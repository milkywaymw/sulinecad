# frozen_string_literal: true

require 'json'
require 'cgi'
require 'time'
require_relative 'board_relations'
require_relative 'board_semantics'
require_relative 'feature_extractor'
require_relative 'threshold_learner'
require_relative 'case_template'
require_relative 'cabinet_type'
require_relative 'cad_source'

module Sulinecad
  # 案例库：把"源线框签名 -> 人工纠正后的板件清单"持久化到 JSON。
  # 生成时签名命中案例就直接按清单恢复板件，跳过 CabinetBuilder 的规则推断，
  # 从而让"同图重复纠正"不再需要改规则。
  #
  # 板件清单是统一、可解释、可比较的格式（板件名 + 局部坐标 mm + 材质），
  # 既是案例库的存储单元，也是后续"板件关系编辑器"和规则归纳的输入。
  # 案例可单条启停、删除，停用后自动回退到基础规则，风险可控。
  module CaseLibrary
    MM_PER_INCH = 25.4
    BASE_HEIGHT_MM = 317.5
    SCHEMA_VERSION = 1
    # 列模板签名里边框宽度只做「档位」比较：CAD 里把一条线挪十几毫米不应让
    # 已经纠正过的柜型失配（例如右端带 470 → 487.5mm）。18/50mm 是结构板厚
    # 与装饰前饰条，必须区分；更宽的端带按 100mm 分档。
    BORDER_THIN_MM = 25.0
    BORDER_BAND_MM = 80.0
    BORDER_WIDE_BUCKET_MM = 100.0

    class << self
      attr_writer :path

      # 案例库文件与设置文件同级（项目根）。可注入路径供测试使用。
      def path
        @path || File.expand_path('../sulinecad_cases.json', __dir__)
      end

      def load
        data = { 'schema' => SCHEMA_VERSION, 'cases' => [] }
        if File.exist?(path)
          begin
            stored = JSON.parse(File.read(path, encoding: 'UTF-8'))
            data['cases'] = stored['cases'] if stored.is_a?(Hash) && stored['cases'].is_a?(Array)
          rescue StandardError => e
            warn "Sulinecad: 读取案例库失败 (#{e.message})，忽略"
          end
        end
        data
      end

      def save_data(data)
        File.write(path, JSON.pretty_generate(data), encoding: 'UTF-8')
      end

      # 线框签名：线段端点相对包围盒左下角，取整到 0.001 inch（约 0.025mm），
      # 端点与线段都排序后拼接。归一化让"居中线框"与"非居中线框"的同形状
      # 图形得到相同签名，避免同一柜型因插入方式不同而漏命中。
      def signature_from_segments(segments)
        return nil if segments.nil? || segments.empty?
        points = segments.flat_map { |a, b| [a, b] }
        min_x = points.map { |p| p[0] }.min
        min_y = points.map { |p| p[1] }.min
        segments.map do |a, b|
          [[a[0] - min_x, a[1] - min_y], [b[0] - min_x, b[1] - min_y]]
            .map { |p| [(p[0] * 1000).round, (p[1] * 1000).round] }
            .sort
        end.sort.inspect
      end

      def signature_from_entity(entity)
        signature_from_segments(segments_from_entity(entity))
      end

      # 源线框的边线（SketchUp 内部单位 inch，局部坐标）。
      def segments_from_entity(entity)
        segments = []
        definition = entity.respond_to?(:definition) ? entity.definition : entity
        Sulinecad::LoopFinder.collect_edges(definition.entities, nil, segments)
        segments
      end

      # 线框断点：X 方向（宽）与 Z 方向（高），单位 mm，相对包围盒左下角。
      # 生成时用新线框的断点重算案例板件，实现同柜型跨尺寸复用。
      def breakpoints_from_segments(segments)
        return nil if segments.nil? || segments.empty?
        xs = segments.flat_map { |a, b| [a[0], b[0]] }
        zs = segments.flat_map { |a, b| [a[1], b[1]] }
        { 'x' => axis_breakpoints(xs), 'z' => axis_breakpoints(zs) }
      end

      # 拓扑签名：断点数量 + 线段在「断点索引空间」里的连接关系。
      # 忽略绝对尺寸，只保留柜型结构，用来匹配同柜型的不同尺寸。
      def topology_from_segments(segments)
        return nil if segments.nil? || segments.empty?
        xs = axis_keys(segments.flat_map { |a, b| [a[0], b[0]] })
        zs = axis_keys(segments.flat_map { |a, b| [a[1], b[1]] })
        pairs = segments.map do |a, b|
          [[xs.index(axis_key(a[0])), zs.index(axis_key(a[1]))],
           [xs.index(axis_key(b[0])), zs.index(axis_key(b[1]))]].sort
        end.sort
        [xs.length, zs.length, pairs].inspect
      end

      # 旧案例只存了线框签名，需要时从签名反推断点/拓扑（签名单位 0.001 inch）。
      def breakpoints_from_signature(signature)
        segments = segments_from_signature(signature)
        segments.nil? ? nil : breakpoints_from_segments(segments)
      end

      def topology_from_signature(signature)
        segments = segments_from_signature(signature)
        segments.nil? ? nil : topology_from_segments(segments)
      end

      # 板件清单：只取 Group（生成器的板件也是 Group），坐标取定义的局部坐标，
      # 单位 mm、保留 2 位，便于人工阅读和手动编辑。
      # `kind` 是按材质判定的板件语义（门板/结构板），对插件生成的柜体和
      # 用户手画的其他柜体一视同仁。
      def boards_from_entity(entity)
        definition = entity.respond_to?(:definition) ? entity.definition : entity
        settings = Settings.load
        definition.entities.grep(Sketchup::Group).map do |group|
          bounds = group.bounds
          material = group.material ? group.material.name.to_s : ''
          {
            'name' => group.name.to_s,
            # 稳定板件 ID：生成时写入，禁用板件重新生成后编号不变。
            'board_id' => group.get_attribute('Sulinecad', 'board_id'),
            'material' => material,
            'kind' => BoardSemantics.kind(material, settings),
            'x0' => mm(bounds.min.x), 'y0' => mm(bounds.min.y), 'z0' => mm(bounds.min.z),
            'x1' => mm(bounds.max.x), 'y1' => mm(bounds.max.y), 'z1' => mm(bounds.max.z)
          }
        end.sort_by do |board|
          if board['board_id'].nil?
            [1, board['x0'], board['y0'], board['z0'],
             board['x1'], board['y1'], board['z1']]
          else
            [0, board['board_id'].to_i]
          end
        end
      end

      # 清单自身包围盒左下角：恢复时减掉它，让板件落回生成器坐标原点。
      def boards_origin(boards)
        return [0.0, 0.0, 0.0] if boards.empty?
        [boards.map { |board| board['x0'] }.min,
         boards.map { |board| board['y0'] }.min,
         boards.map { |board| board['z0'] }.min]
      end

      # 保存一条案例。同一签名重复保存会覆盖旧记录（保留 id 和启用状态）。
      # cabinet_type 可显式指定子类型（如「衣柜-开放」）；为空时沿用旧记录或从块名推断。
      def save(source, cabinet, notes = '', cabinet_type = nil)
        segments = segments_from_entity(source)
        signature = signature_from_segments(segments)
        raise '源线框中没有可识别的边线。' if signature.nil?
        boards = boards_from_entity(cabinet)
        raise '纠正柜体中没有板件（Group）。' if boards.empty?

        type = cabinet_type.to_s.strip
        type = CabinetType.from_entity(source).to_s if type.empty?
        record = upsert_case(
          signature: signature,
          segments: segments,
          source_name: source_name(source),
          boards: boards,
          cabinet_type: type,
          notes: notes,
          settings: Sulinecad::Settings.load
        )
        DebugLog.log("case saved: id=#{record['id']} source=#{record['source_name']} " \
                     "boards=#{boards.length}")
        record
      end

      # 从纠正报告直接保存案例（纯数据，不需要 SketchUp 模型）。
      # 用于把历史纠正报告离线导入成可回放的案例；persist: false 只预览不写盘。
      # 返回案例记录；报告缺少签名或纠正板件时返回 nil。
      def save_from_report(report, cabinet_type: nil, notes: nil, persist: true)
        status = report_import_status(report)
        return nil if status[:signature].nil? || status[:boards].zero?

        record = upsert_case(
          signature: status[:signature],
          segments: segments_from_signature(status[:signature]),
          source_name: status[:source],
          boards: report_corrected_boards(report),
          cabinet_type: cabinet_type,
          notes: notes.nil? ? report_note(report) : notes.to_s,
          settings: report_settings(report),
          persist: persist
        )
        DebugLog.log("case from report: id=#{record['id']} source=#{record['source_name']} " \
                     "boards=#{record['boards'].length} persist=#{persist}")
        record
      end

      # 纠正报告能否安全导入的体检结果（纯数据）。
      # trusted 只在 v1.38.0+ 报告里才可能为 true：更早的报告没有方向判定，
      # generated / corrected 可能被 entityID 顺序排反。
      def report_import_status(report)
        signature = report_source_signature(report)
        boards = report_corrected_boards(report)
        breakpoints = signature.nil? ? nil : breakpoints_from_signature(signature)
        width = breakpoints && Array(breakpoints['x']).last.to_f
        height = breakpoints && Array(breakpoints['z']).last.to_f
        board_width = boards.empty? ? 0.0 : boards.map { |board| board['x1'].to_f }.max
        board_height = boards.empty? ? 0.0 : boards.map { |board| board['z1'].to_f }.max
        direction = report_direction_status(report)
        stale = report_stale?(report)
        {
          signature: signature,
          source: report_source_name(report),
          boards: boards.length,
          direction: direction,
          trusted: %w[ok swapped swapped_by_user].include?(direction) && !stale,
          stale: stale,
          width_delta: width.nil? ? nil : (board_width - width).round(2),
          height_delta: height.nil? ? nil : (board_height - height).round(2)
        }
      end

      # 模板回放校验：用保存的模板按保存时的断点重新展开，
      # 与案例板件逐块比较。返回 nil 表示没有模板（跨尺寸不可用）。
      def template_replay_diff(record, settings = nil)
        template = record['template']
        breakpoints = breakpoints_from_signature(record['signature'])
        return nil unless template.is_a?(Hash) && breakpoints

        expected = normalize_boards(record['boards'], record['origin'] || [0.0, 0.0, 0.0])
        # 回放校验只关心结构：深度 / 板厚取案例板件的实测值，
        # 避免报告里的设置快照与柜体实际深度不一致时误报。
        analysis = Sulinecad::BoardRelations.analyze(expected)
        base = settings || (record['settings'].is_a?(Hash) ? record['settings'] : Sulinecad::Settings.load)
        thickness = analysis['thickness'].to_f
        thickness = base['board_thickness_mm'].to_f if thickness <= 0.01
        depth = analysis['depth'].to_f
        depth = base['depth_mm'].to_f if depth <= 0.01
        replay_settings = base.merge('board_thickness_mm' => thickness, 'depth_mm' => depth)

        actual = Sulinecad::CaseTemplate.boards(template, breakpoints, replay_settings)
        diff = board_set_diff(expected, actual, thickness + 0.05)
        diff.merge('columns' => template['columns'].to_i,
                   'replayed' => actual.length, 'expected' => expected.length)
      end

      # 从当前选择集保存：选中「源线框 + 纠正柜体」两个对象即可。
      # 如果同时选中了生成柜体和纠正柜体（三个对象），自动判断哪个是纠正件。
      def save_from_selection
        model = Sketchup.active_model
        return '请先打开模型。' if model.nil?
        selected = model.selection.to_a
        source = selected.find { |entity| CadSource.source?(entity) }
        source ||= selected.find { |entity| entity.respond_to?(:definition) }
        cabinets = selected.reject { |entity| entity.equal?(source) }
                            .select { |entity| cabinet_entity?(entity) }
        if source.nil? || cabinets.empty?
          return '请同时选中「源线框」和「人工纠正后的柜体」两个对象。'
        end

        cabinet, direction = pick_corrected(source, cabinets)
        if cabinet.nil?
          return '无法判断哪个是纠正柜体，请只选中「源线框 + 纠正柜体」两个对象。'
        end
        begin
          record = save(source, cabinet)
          note = direction && direction[:status] == 'swapped' ? '（已自动识别纠正件）' : ''
          "已保存案例 #{record['id']}（#{record['boards'].length} 块板）#{note}。"
        rescue StandardError => e
          "保存失败：#{e.message}"
        end
      end

      # 最近一次 find 的匹配过程：候选案例、命中方式、拒绝原因。
      # 生成时把它并进 GenerationTrace，面板就能回答「案例为什么没命中」。
      attr_reader :match_trace

      MATCH_ATTEMPT_LIMIT = 40

      def start_match_trace(segments, settings = nil)
        @match_trace = {
          'signature' => signature_from_segments(segments),
          'settings' => settings.is_a?(Hash) ? {
            'depth_mm' => settings['depth_mm'],
            'board_thickness_mm' => settings['board_thickness_mm']
          } : nil,
          'attempts' => []
        }
      end

      # 记录一次匹配判定；超出上限后不再追加，避免大案例库把属性撑爆。
      def match_attempt(stage, case_data = nil, reason = nil, details = {})
        return unless @match_trace
        return if @match_trace['attempts'].length >= MATCH_ATTEMPT_LIMIT
        @match_trace['attempts'] << {
          'stage' => stage.to_s,
          'case_id' => case_data.is_a?(Hash) ? case_data['id'] : nil,
          'source_name' => case_data.is_a?(Hash) ? case_data['source_name'] : nil,
          'reason' => reason.to_s,
          'details' => details
        }
      end

      # 按线框线段查找已启用案例，未命中返回 nil。
      # settings 存在时检查保存时的板厚/深度快照，设置改变就不恢复旧参数，回退基础规则。
      # 先按精确签名命中（同尺寸、零风险）；未命中再按拓扑签名匹配同柜型，
      # 用新线框断点重算案例板件，实现改尺寸后继续复用。
      def find(segments, settings = nil, cabinet_type = nil)
        start_match_trace(segments, settings)
        signature = signature_from_segments(segments)
        if signature.nil?
          match_attempt('signature', nil, 'signature_empty')
          return nil
        end
        @match_trace['cabinet_type'] = cabinet_type.to_s
        cases = load['cases'].select { |case_data| case_data['enabled'] }
        match_attempt('library', nil, 'enabled_cases', 'count' => cases.length)

        # 柜类型优先：块名已经写明柜型时，只在同类案例里找，
        # 避免衣柜/书桌同构误命中。子类型没有案例时回退到基础类型
        # （衣柜-开放 -> 衣柜），同类都没有再回退到全库。
        type_candidates(cabinet_type).each do |candidate_type|
          same_type = cases.select { |case_data| case_type(case_data) == candidate_type }
          if same_type.empty?
            match_attempt('type', nil, 'no_case_for_type', 'type' => candidate_type.to_s)
            next
          end
          hit = find_in_cases(segments, settings, same_type, candidate_type, false)
          return hit if hit
        end

        match_attempt('fallback', nil, 'global_library')
        find_in_cases(segments, settings, cases, nil, true)
      end

      # 在一组案例里按「精确签名 -> 拓扑 -> 列模板 -> 类型模板」查找。
      # allow_global_fallback 只在最后全库回退时为 true；按柜类型查找时不跨类型兜底。
      def find_in_cases(segments, settings, cases, cabinet_type, allow_global_fallback = true)
        signature = signature_from_segments(segments)
        exact = cases.find { |case_data| case_data['signature'] == signature }
        if exact
          if settings.nil? || settings_compatible?(exact, settings)
            match_attempt('exact', exact, 'hit', 'matched_by' => 'signature')
            return exact
          end
          match_attempt('exact', exact, 'settings_mismatch',
                        'snapshot' => exact['settings'],
                        'current' => {
                          'depth_mm' => settings['depth_mm'],
                          'board_thickness_mm' => settings['board_thickness_mm']
                        })

          # 签名完全相同、只是柜深设置变了：仍可复用，用模板 / 参数关系按当前深度重算，
          # 不要直接丢弃案例回退到规则（否则改一次深度就丢失人工纠正）。
          replay = depth_replay(exact, segments, settings)
          return replay if replay
          match_attempt('depth_replay', exact, 'replay_failed')
          return nil
        end
        match_attempt('exact', nil, 'no_exact_signature',
                      'type' => cabinet_type.to_s, 'candidates' => cases.length)

        topology = topology_from_segments(segments)
        column_signature = column_signature_from_segments(segments)
        if topology && column_signature
          # 拓扑签名太粗，不同柜型可能同构（例如边框 18mm vs 50mm）。
          # 再用列模板签名（Z 结构 / 贯通横线 / 左右边框宽）卡一道，避免误命中。
          candidates = cases.select do |case_data|
            reasons = []
            reasons << 'topology' unless topology_of(case_data) == topology
            reasons << 'column_signature' unless column_signature_of(case_data) == column_signature
            reasons << 'thickness' if settings && !thickness_compatible?(case_data, settings)
            match_attempt('topology', case_data, reasons.join('+')) unless reasons.empty?
            reasons.empty?
          end
          unless candidates.empty?
            candidate = candidates.max_by { |case_data| case_data['updated_at'].to_s }
            match_attempt('topology', candidate, 'hit', 'matched_by' => 'topology')
            upgraded = candidate.dup
            upgraded['relations'] = parametric_relations_for(candidate)
            upgraded['matched_by'] = 'topology'
            DebugLog.log("case topology hit: id=#{candidate['id']} source=#{candidate['source_name']}")
            return upgraded
          end
        else
          match_attempt('topology', nil, 'topology_or_column_signature_unavailable')
        end

        # 已知柜类型时结构由类型决定：不再要求列签名完全一致，
        # 只要 Z 行结构与模板一致即可按模板展开（几何只提供尺寸和列数）。
        if cabinet_type && !cabinet_type.to_s.empty?
          by_type = cases.select do |case_data|
            reasons = []
            reasons << 'thickness' if settings && !thickness_compatible?(case_data, settings)
            reasons << 'type_template' unless type_template_compatible?(case_data, segments)
            match_attempt('type', case_data, reasons.join('+')) unless reasons.empty?
            reasons.empty?
          end
          unless by_type.empty?
            candidate = by_type.max_by { |case_data| case_data['updated_at'].to_s }
            template = template_for(candidate)
            if template
              match_attempt('type', candidate, 'hit',
                            'matched_by' => 'type', 'columns' => template['columns'])
              upgraded = candidate.dup
              upgraded['template'] = template
              upgraded['matched_by'] = 'type'
              DebugLog.log("case type hit: type=#{cabinet_type} id=#{candidate['id']} " \
                           "columns=#{template['columns']} source=#{candidate['source_name']}")
              return upgraded
            end
            match_attempt('type', candidate, 'template_missing')
          end
        end

        find_by_column_template(segments, settings) if allow_global_fallback
      end

      # 案例的柜类型：优先用保存时记录的字段，旧案例从源块名推断。
      def case_type(case_data)
        type = case_data['cabinet_type'].to_s.strip
        return type unless type.empty?
        CabinetType.from_name(case_data['source_name'])
      end

      # 柜类型匹配候选：精确子类型 -> 去尾部序号 -> 基础类型。
      def type_candidates(cabinet_type)
        CabinetType.type_candidates(cabinet_type)
      end

      # 类型模板只要求 Z 行结构与模板一致；X 方向列数可变，缺边框线也能补。
      def type_template_compatible?(case_data, segments)
        template = template_for(case_data)
        return false if template.nil?
        breakpoints = breakpoints_from_segments(segments)
        return false if breakpoints.nil?
        z = Array(breakpoints['z'])
        source = template['source_breakpoints'] || {}
        source_z = Array(source['z'])
        return false if source_z.empty?
        return false unless z.length == source_z.length
        # 行的通宽结构也要一致：模板里某一行是通宽横线时，新图对应位置
        # 也必须是通宽横线。否则「只在某一列有的层板线」会被当成整行，
        # 把每列门都从该层板线开始生成（2026-12-02 四门衣柜纠正）。
        template_rows = column_signature_of(case_data)
        current_rows = column_signature_from_segments(segments)
        if template_rows && current_rows &&
           Array(template_rows[1]) != Array(current_rows[1])
          return false
        end
        # 单列模板里的「每列板」其实是通宽板（背板/层板/后挡板），
        # 不能复制到多列；多列图纸回退基础规则。
        if template['columns'].to_i == 1
          return false unless Sulinecad::CaseTemplate.column_count(template, breakpoints) == 1
        end
        true
      end

      # 案例保存时的设置与当前设置是否一致（老案例无快照则视为兼容）。
      def settings_compatible?(case_data, settings)
        snapshot = case_data['settings']
        return true unless snapshot.is_a?(Hash)
        %w[board_thickness_mm depth_mm].all? do |key|
          (snapshot[key].to_f - settings[key].to_f).abs < 0.01
        end
      end

      # 跨尺寸匹配只要求板厚一致：深度由锚点 back/back_front 跟随当前设置。
      def thickness_compatible?(case_data, settings)
        snapshot = case_data['settings']
        return true unless snapshot.is_a?(Hash)
        (snapshot['board_thickness_mm'].to_f - settings['board_thickness_mm'].to_f).abs < 0.01
      end

      # 列数变化（如 3 门改 4 门）：按「固定框架 + 每列重复」模板匹配同柜型。
      def find_by_column_template(segments, settings)
        signature = column_signature_from_segments(segments)
        if signature.nil?
          match_attempt('column_template', nil, 'column_signature_unavailable')
          return nil
        end
        candidates = load['cases'].select do |case_data|
          reasons = []
          reasons << 'disabled' unless case_data['enabled']
          reasons << 'thickness' if settings && !thickness_compatible?(case_data, settings)
          reasons << 'column_signature' unless column_signature_of(case_data) == signature
          match_attempt('column_template', case_data, reasons.join('+')) unless reasons.empty?
          reasons.empty?
        end
        if candidates.empty?
          match_attempt('column_template', nil, 'no_candidate')
          return nil
        end
        candidate = candidates.max_by { |case_data| case_data['updated_at'].to_s }
        template = template_for(candidate)
        if template.nil?
          match_attempt('column_template', candidate, 'template_missing')
          return nil
        end
        # 单列模板的「每列板」是通宽板（背板/层板/后挡板），不能套到多列图纸。
        if template['columns'].to_i == 1
          breakpoints = breakpoints_from_segments(segments)
          unless breakpoints &&
                 Sulinecad::CaseTemplate.column_count(template, breakpoints) == 1
            match_attempt('column_template', candidate, 'single_column_not_applicable')
            return nil
          end
        end
        match_attempt('column_template', candidate, 'hit',
                      'matched_by' => 'template', 'columns' => template['columns'])
        upgraded = candidate.dup
        upgraded['template'] = template
        upgraded['matched_by'] = 'template'
        DebugLog.log("case template hit: id=#{candidate['id']} columns=#{template['columns']} " \
                     "source=#{candidate['source_name']}")
        upgraded
      end

      # 按案例清单生成柜体实例，跳过规则推断。
      # breakpoints 为本次源线框的断点；关系里含 wx/wz 锚点时按它重算板件。
      def build(case_data, settings, origin = [0.0, 0.0, 0.0], shift_x = 0.0, shift_y = 0.0, breakpoints = nil)
        model = Sketchup.active_model
        name = "#{settings['name_prefix']}01"
        definition = model.definitions.add(name)
        origin_x, origin_y, origin_z = case_data['origin'] || [0.0, 0.0, 0.0]
        boards = normalize_boards(case_data['boards'], [origin_x, origin_y, origin_z])
        # 旧案例没有 ID 时按原始索引补齐，保证新生成的柜体也带稳定标识。
        boards.each_with_index { |board, i| board['board_id'] = (board['board_id'] || i).to_i }
        # 有板件关系时按参数重算（工艺关系驱动），否则直接用保存时的绝对坐标。
        # 列数变化的模板匹配优先：按新线框列数展开「固定框架 + 每列重复板」。
        if %w[template type depth].include?(case_data['matched_by']) &&
           case_data['template'].is_a?(Hash) && breakpoints
          boards = Sulinecad::CaseTemplate.boards(case_data['template'], breakpoints, settings)
        elsif case_data['relations']
          # 精确签名命中时按案例保存的参数恢复，保持原样；
          # 只有跨尺寸（拓扑/模板）命中才用本次线框断点与当前设置覆盖。
          overrides = case_data['matched_by'] ? parametric_overrides(case_data['relations'], settings, breakpoints) : {}
          boards = Sulinecad::BoardRelations.apply(boards, case_data['relations'], overrides)
        end
        thin_name = settings['thin_panel_material'].to_s.strip
        boards.each do |board|
          material_name = board['material'].to_s.strip
          material_name = thin_name if material_name.empty? && board['name'] == '格子薄板'
          material = material_name.empty? ? nil : Sulinecad::CabinetBuilder.resolve_material(material_name)
          group = Sulinecad::CabinetBuilder.add_box(
            definition.entities,
            board['x0'] / MM_PER_INCH, board['x1'] / MM_PER_INCH,
            board['y0'] / MM_PER_INCH, board['y1'] / MM_PER_INCH,
            board['z0'] / MM_PER_INCH, board['z1'] / MM_PER_INCH,
            board['name'], material
          )
          # 禁用板件后重新生成：剩余板件保留原 ID，拾取时不会重新编号。
          group.set_attribute('Sulinecad', 'board_id', board['board_id'].to_i) if group && board['board_id']
        end
        transform = Geom::Transformation.translation(
          Geom::Vector3d.new(origin[0] + shift_x, origin[1] + shift_y,
                             origin[2] + BASE_HEIGHT_MM / MM_PER_INCH)
        )
        instance = model.active_entities.add_instance(definition, transform)
        instance.name = name
        # 稳定标识：关系改了板件几何后仍能按 ID 找到原案例，重新打开编辑器。
        instance.set_attribute('Sulinecad', 'case_id', case_data['id'].to_i)
        body_name = settings['body_material'].to_s.strip
        instance.material = Sulinecad::CabinetBuilder.resolve_material(body_name) unless body_name.empty?
        instance
      end

      def set_enabled(id, enabled)
        data = load
        record = data['cases'].find { |case_data| case_data['id'] == id.to_i }
        return false unless record
        record['enabled'] = !!enabled
        record['updated_at'] = Time.now.iso8601
        save_data(data)
        DebugLog.log("case #{record['id']} enabled=#{record['enabled']}")
        true
      end

      def delete(id)
        data = load
        before = data['cases'].length
        data['cases'].reject! { |case_data| case_data['id'] == id.to_i }
        return false if data['cases'].length == before
        save_data(data)
        DebugLog.log("case #{id} deleted")
        true
      end

      def clear
        save_data({ 'schema' => SCHEMA_VERSION, 'cases' => [] })
      end

      def list
        load['cases'].map do |case_data|
          {
            id: case_data['id'], source: case_data['source_name'].to_s,
            boards: case_data['boards'].length, enabled: case_data['enabled'],
            notes: case_data['notes'].to_s
          }
        end
      end

      # 可视化管理界面：列出案例，支持单条启停与删除，便于查看影响范围与回退。
      def show_dialog
        dialog = UI::HtmlDialog.new(
          dialog_title: 'Sulinecad 案例库',
          preferences_key: 'SulinecadCaseLibrary',
          width: 760, height: 520, center: true
        )
        dialog.add_action_callback('toggle') do |_context, id|
          record = load['cases'].find { |case_data| case_data['id'] == id.to_i }
          set_enabled(id, !record['enabled']) if record
          dialog.set_html(html)
        end
        dialog.add_action_callback('remove') do |_context, id|
          delete(id)
          dialog.set_html(html)
        end
        dialog.set_html(html)
        dialog.show
        dialog
      end

      # 案例原始板件（带稳定 ID、归一化到生成器局部坐标），供编辑器使用。
      # 不能用当前柜体板件：关系里的 b{i} 按案例原始编号解释，
      # 禁用板件重新生成后按当前柜体重新编号会指向另一块板。
      def boards_with_ids(case_data)
        origin = case_data['origin'] || [0.0, 0.0, 0.0]
        assign_stable_ids(normalize_boards(case_data['boards'], origin))
      end

      # 按板件几何找对应案例（编辑器用选中柜体反查案例，不依赖线框签名）。
      def find_case_by_boards(boards)
        target = normalize_boards(boards, boards_origin(boards))
                 .map { |board| board_signature(board) }.sort
        load['cases'].find do |case_data|
          case_boards = normalize_boards(case_data['boards'], case_data['origin'] || [0.0, 0.0, 0.0])
          case_boards.map { |board| board_signature(board) }.sort == target
        end
      end

      # 更新案例的板件关系；关系由编辑器生成，下一次生成时生效。
      def update_relations(id, relations)
        data = load
        record = data['cases'].find { |case_data| case_data['id'] == id.to_i }
        return false unless record
        record['relations'] = relations
        # 用户手工编辑过关系后，不再自动升级成断点表达式，避免覆盖人工意图。
        record['relations_edited'] = true
        record['updated_at'] = Time.now.iso8601
        save_data(data)
        DebugLog.log("case #{record['id']} relations updated")
        true
      end

      private

      # 写入（或预览）一条案例记录。save / save_from_report 共用。
      def upsert_case(signature:, segments:, source_name:, boards:, cabinet_type:, notes:,
                      settings:, persist: true)
        data = load
        existing = data['cases'].find { |case_data| case_data['signature'] == signature }
        type = cabinet_type.to_s.strip
        type = existing['cabinet_type'].to_s.strip if type.empty? && existing
        type = CabinetType.from_name(source_name).to_s if type.empty?
        origin = boards_origin(boards)
        normalized = normalize_boards(boards, origin)
        # 稳定 ID：生成柜体已有 ID 则沿用（禁用/删板后不重排），
        # 人工纠正或旧案例缺失时补未占用编号。
        assign_stable_ids(normalized)
        boards.each_with_index { |board, i| board['board_id'] = normalized[i]['board_id'] }
        breakpoints = segments ? breakpoints_from_segments(segments) : breakpoints_from_signature(signature)
        # 板件几何变了说明人工又改过柜体：必须重建关系，
        # 否则旧 fixed(...) 会让重新生成恢复成旧尺寸。板件未变才保留用户编辑过的关系。
        keep_relations = existing && existing['relations'] && same_boards?(existing, normalized)
        relations = if keep_relations
          existing['relations']
        else
          Sulinecad::BoardRelations.infer_relations(
            normalized,
            breakpoints && breakpoints['x'],
            breakpoints && breakpoints['z']
          )
        end
        topology = segments ? topology_from_segments(segments) : topology_from_signature(signature)
        column_signature = if segments
                             column_signature_from_segments(segments)
                           else
                             column_signature_from_signature(signature)
                           end
        record = {
          'id' => existing ? existing['id'] : next_id(data),
          'source_name' => source_name.to_s,
          'cabinet_type' => type,
          'signature' => signature,
          'topology' => topology,
          'column_signature' => column_signature,
          'template' => Sulinecad::CaseTemplate.build(normalized, breakpoints),
          # L2 训练特征：线框横线相对外宽的跨度，供参数学习反推通宽判断阈值。
          'features' => segments.is_a?(Array) ? Sulinecad::FeatureExtractor.extract(segments) : {},
          'origin' => origin,
          'boards' => boards,
          'relations' => relations,
          'relations_edited' => keep_relations ? existing['relations_edited'] : false,
          'settings' => {
            'board_thickness_mm' => settings['board_thickness_mm'].to_f,
            'depth_mm' => settings['depth_mm'].to_f
          },
          'notes' => notes.to_s,
          'enabled' => existing ? existing['enabled'] : true,
          'created_at' => existing ? existing['created_at'] : Time.now.iso8601,
          'updated_at' => Time.now.iso8601
        }
        if persist
          if existing
            data['cases'][data['cases'].index(existing)] = record
          else
            data['cases'] << record
          end
          save_data(data)
        end
        record
      end

      # 精确签名命中但柜深快照不同：优先用模板按当前深度重算，
      # 模板不适用时退回参数关系；两者都不可用才放弃案例。
      def depth_replay(case_data, segments, settings)
        breakpoints = breakpoints_from_segments(segments)
        template = template_for(case_data)
        if template && breakpoints
          match_attempt('depth_replay', case_data, 'hit',
                        'matched_by' => 'depth', 'by' => 'template')
          upgraded = case_data.dup
          upgraded['template'] = template
          upgraded['matched_by'] = 'depth'
          DebugLog.log("case depth replay: id=#{case_data['id']} by=template " \
                       "source=#{case_data['source_name']}")
          return upgraded
        end

        relations = parametric_relations_for(case_data)
        unless relations && Sulinecad::BoardRelations.parametric?(relations)
          match_attempt('depth_replay', case_data, 'no_template_or_relations')
          return nil
        end
        match_attempt('depth_replay', case_data, 'hit',
                      'matched_by' => 'depth', 'by' => 'relations')

        upgraded = case_data.dup
        upgraded['relations'] = relations
        upgraded['matched_by'] = 'depth'
        DebugLog.log("case depth replay: id=#{case_data['id']} by=relations " \
                     "source=#{case_data['source_name']}")
        upgraded
      end

      def report_source_signature(report)
        value = fetch_path(report, 'source', 'signature')
        value.to_s.strip.empty? ? nil : value.to_s
      end

      def report_source_name(report)
        fetch_path(report, 'source', 'name').to_s
      end

      def report_corrected_boards(report)
        boards = fetch_path(report, 'cabinets', 'corrected', 'boards')
        boards.is_a?(Array) ? boards.select { |board| board.is_a?(Hash) } : []
      end

      # 报告的设置快照只用来记录板厚 / 柜深；缺失字段回退当前设置。
      def report_settings(report)
        current = Sulinecad::Settings.load
        stored = fetch_path(report, 'settings')
        return current unless stored.is_a?(Hash)

        current.merge(
          'board_thickness_mm' => stored['board_thickness_mm'] || current['board_thickness_mm'],
          'depth_mm' => stored['depth_mm'] || current['depth_mm']
        )
      end

      def report_note(report)
        exported = report.is_a?(Hash) ? report['exported_at'].to_s : ''
        version = report.is_a?(Hash) ? report['version'].to_s : ''
        parts = ['来自纠正报告']
        parts << "v#{version}" unless version.empty?
        parts << exported unless exported.empty?
        parts.join(' ')
      end

      def report_direction_status(report)
        direction = fetch_path(report, 'analysis', 'direction')
        case direction
        when Hash then direction['status'].to_s
        when String then direction
        else
          value = fetch_path(report, 'hints', 'direction_status')
          value.to_s
        end
      end

      def report_stale?(report)
        direction = fetch_path(report, 'analysis', 'direction')
        direction.is_a?(Hash) && direction['stale'] == true
      end

      # 模板回放只保证结构一致：表达式求值有 0.01mm 级浮点误差，
      # 列板还会被吸附到 CAD 分隔线（允许一个板厚内的画图误差）。
      # 因此 x 方向按板厚容差、y/z 按 0.05mm 容差做一一配对。
      def board_set_diff(expected, actual, x_tolerance = 0.05)
        tolerance = 0.05
        remaining = actual.dup
        missing = []
        expected.each do |board|
          index = remaining.index { |candidate| same_board?(board, candidate, tolerance, x_tolerance) }
          if index
            remaining.delete_at(index)
          else
            missing << board_key(board)
          end
        end
        { 'ok' => missing.empty? && remaining.empty?,
          'missing' => missing,
          'extra' => remaining.map { |board| board_key(board) } }
      end

      def same_board?(a, b, tolerance, x_tolerance)
        return false unless a['name'].to_s == b['name'].to_s
        return false unless a['material'].to_s == b['material'].to_s

        yz_ok = %w[y0 z0 y1 z1].all? do |face|
          (a[face].to_f - b[face].to_f).abs <= tolerance
        end
        return false unless yz_ok

        (a['x0'].to_f - b['x0'].to_f).abs <= x_tolerance &&
          (a['x1'].to_f - b['x1'].to_f).abs <= x_tolerance
      end

      def board_key(board)
        [board['name'].to_s, board['material'].to_s,
         board['x0'].to_f.round(2), board['y0'].to_f.round(2), board['z0'].to_f.round(2),
         board['x1'].to_f.round(2), board['y1'].to_f.round(2), board['z1'].to_f.round(2)]
      end

      def fetch_path(hash, *keys)
        keys.reduce(hash) do |value, key|
          return nil unless value.respond_to?(:[])

          value[key]
        end
      end

      def column_signature_from_signature(signature)
        segments = segments_from_signature(signature)
        segments.nil? ? nil : column_signature_from_segments(segments)
      end

      def topology_of(case_data)
        return case_data['topology'] if case_data['topology']
        topology_from_signature(case_data['signature'])
      end

      # 列模板签名：只看 Z 结构、贯通内宽的横线分布、左右边框宽度，
      # 忽略列数，所以 3 门/4 门能落到同一个柜型。
      def column_signature_from_segments(segments)
        return nil if segments.nil? || segments.empty?
        xs = axis_keys(segments.flat_map { |a, b| [a[0], b[0]] })
        zs = axis_keys(segments.flat_map { |a, b| [a[1], b[1]] })
        return nil if xs.length < 4 || zs.length < 2
        inner_left = 1
        inner_right = xs.length - 2
        horizontal = zs.each_index.map do |z_index|
          segments.any? do |a, b|
            za = zs.index(axis_key(a[1]))
            zb = zs.index(axis_key(b[1]))
            xa = xs.index(axis_key(a[0]))
            xb = xs.index(axis_key(b[0]))
            za == z_index && zb == z_index &&
              [xa, xb].min <= inner_left && [xa, xb].max >= inner_right
          end
        end
        left_border = (xs[1] - xs[0]) * MM_PER_INCH
        right_border = (xs[-1] - xs[-2]) * MM_PER_INCH
        [zs.length, horizontal, border_bucket(left_border), border_bucket(right_border)]
      end

      def column_signature_of(case_data)
        # 老案例存的是精确边框宽度，直接比较会让「稍微改一点尺寸」失配；
        # 匹配时统一从签名按档位重算，新旧案例用同一套容差。
        segments = segments_from_signature(case_data['signature'])
        return column_signature_from_segments(segments) if segments

        case_data['column_signature']
      end

      # 边框宽度档位：结构板厚 / 装饰端带 / 宽端带（按 100mm 分档）。
      def border_bucket(width_mm)
        width = width_mm.to_f
        return 't' if width <= BORDER_THIN_MM
        return 'b' if width <= BORDER_BAND_MM

        "w#{(width / BORDER_WIDE_BUCKET_MM).round}"
      end

      def template_for(case_data)
        template = case_data['template'].is_a?(Hash) ? case_data['template'] : nil
        if template.nil?
          breakpoints = breakpoints_from_signature(case_data['signature'])
          return nil if breakpoints.nil?
          template = Sulinecad::CaseTemplate.build(boards_with_ids(case_data), breakpoints)
        end
        return nil if template.nil?
        ensure_borders(template)
      end

      # 老模板没有左右边框宽度：从源断点补出来，应用时才能补画缺失的侧板线。
      def ensure_borders(template)
        return template if template['left_border'] && template['right_border']
        x = Array((template['source_breakpoints'] || {})['x']).map(&:to_f)
        return template if x.length < 2
        template['left_border'] ||= (x[1] - x[0]).round(2)
        template['right_border'] ||= (x[-1] - x[-2]).round(2)
        template
      end

      # 旧案例（关系全 fixed）升级成断点表达式；用户手工编辑过的保持原样。
      def parametric_relations_for(case_data)
        relations = case_data['relations']
        return relations if Sulinecad::BoardRelations.parametric?(relations)
        return relations if case_data['relations_edited']
        breakpoints = breakpoints_from_signature(case_data['signature'])
        return relations if breakpoints.nil?
        boards = boards_with_ids(case_data)
        return relations if boards.empty?
        Sulinecad::BoardRelations.infer_relations(boards, breakpoints['x'], breakpoints['z'])
      end

      # 生成时用本次线框断点覆盖案例参数；关系不是断点表达式时不做覆盖。
      def parametric_overrides(relations, settings, breakpoints)
        return {} unless breakpoints.is_a?(Hash)
        return {} unless Sulinecad::BoardRelations.parametric?(relations)
        x_breakpoints = Array(breakpoints['x'])
        z_breakpoints = Array(breakpoints['z'])
        return {} if x_breakpoints.empty? || z_breakpoints.empty?
        {
          'x_breakpoints' => x_breakpoints,
          'z_breakpoints' => z_breakpoints,
          'width' => x_breakpoints.last.to_f,
          'height' => z_breakpoints.last.to_f,
          'depth' => settings['depth_mm'].to_f,
          'thickness' => settings['board_thickness_mm'].to_f
        }
      end

      def segments_from_signature(signature)
        return nil if signature.nil? || signature.to_s.strip.empty?
        points = JSON.parse(signature)
        return nil unless points.is_a?(Array) && !points.empty?
        points.map do |a, b|
          [[a[0].to_f / 1000.0, a[1].to_f / 1000.0],
           [b[0].to_f / 1000.0, b[1].to_f / 1000.0]]
        end
      rescue StandardError
        nil
      end

      def axis_breakpoints(values)
        return [] if values.empty?
        min = values.min
        values.map { |value| ((value - min) * MM_PER_INCH).round(2) }.uniq.sort
      end

      def axis_keys(values)
        values.map { |value| axis_key(value) }.uniq.sort
      end

      def axis_key(value)
        value.to_f.round(4)
      end

      # 稳定 ID：已有且不重复的保留，缺失或冲突的分配未占用编号。
      def assign_stable_ids(boards)
        used = {}
        boards.each do |board|
          id = board['board_id']
          id = nil if id && used[id.to_i]
          board['board_id'] = id ? id.to_i : nil
          used[board['board_id']] = true unless board['board_id'].nil?
        end
        candidate = 0
        boards.each do |board|
          next unless board['board_id'].nil?
          candidate += 1 while used[candidate]
          board['board_id'] = candidate
          used[candidate] = true
        end
        boards
      end

      def html
        rows = list.map do |item|
          status = item[:enabled] ? '启用' : '停用'
          action = item[:enabled] ? '停用' : '启用'
          [
            '<tr>',
            "<td>#{item[:id]}</td>",
            "<td>#{CGI.escapeHTML(item[:source])}</td>",
            "<td>#{item[:boards]}</td>",
            "<td>#{status}</td>",
            "<td>#{CGI.escapeHTML(item[:notes])}</td>",
            '<td>',
            %Q{<button onclick="sketchup.toggle(#{item[:id]})">#{action}</button>},
            %Q{<button onclick="sketchup.remove(#{item[:id]})">删除</button>},
            '</td></tr>'
          ].join
        end.join
        empty = list.empty? ? '<tr><td colspan="6">（暂无案例，选中源线框+纠正柜体后执行"保存为案例"）</td></tr>' : ''
        <<~HTML
          <!DOCTYPE html>
          <html lang="zh-CN">
          <head>
            <meta charset="utf-8">
            <style>
              body { font-family: "Microsoft YaHei", sans-serif; font-size: 13px; padding: 16px; color: #333; }
              h3 { margin: 0 0 8px; font-size: 16px; }
              .hint { color: #888; font-size: 11px; margin-bottom: 12px; }
              table { border-collapse: collapse; width: 100%; }
              th, td { border: 1px solid #ddd; padding: 6px 8px; text-align: left; }
              th { background: #f5f5f5; }
              button { padding: 3px 10px; cursor: pointer; margin-right: 4px; }
            </style>
          </head>
          <body>
            <h3>Sulinecad 案例库</h3>
            <div class="hint">签名命中时按人工纠正的板件清单直接恢复，跳过规则推断；停用后回退到基础规则。</div>
            <table>
              <tr><th>ID</th><th>源线框</th><th>板件数</th><th>状态</th><th>备注</th><th>操作</th></tr>
              #{empty}#{rows}
            </table>
          </body>
          </html>
        HTML
      end

      def next_id(data)
        ids = data['cases'].map { |case_data| case_data['id'].to_i }
        ids.empty? ? 1 : ids.max + 1
      end

      def source_name(entity)
        definition = entity.respond_to?(:definition) ? entity.definition : entity
        CadSource.cad_block_name(definition) || definition.name.to_s
      end

      def cabinet_entity?(entity)
        return false unless entity.respond_to?(:definition) || entity.is_a?(Sketchup::Group)
        definition = entity.respond_to?(:definition) ? entity.definition : entity
        definition.entities.grep(Sketchup::Group).any?
      end

      # 选了一个柜体直接用；选了两个时用当前代码重新生成，判断哪个更接近生成结果。
      def pick_corrected(source, cabinets)
        return [cabinets.first, nil] if cabinets.length == 1
        return [nil, nil] unless defined?(Sulinecad::CorrectionReport)

        _generated, corrected, direction =
          Sulinecad::CorrectionReport.infer_direction(
            source, cabinets.first(2), Sulinecad::Settings.load
          )
        [corrected, direction]
      rescue StandardError => e
        DebugLog.log("CaseLibrary pick_corrected failed: #{e.message}")
        [nil, nil]
      end

      def mm(value)
        (value * MM_PER_INCH).round(2)
      end

      # 把板件清单坐标减掉包围盒左下角，转为生成器使用的局部坐标。
      def board_signature(board)
        [board['name'].to_s, board['x0'], board['x1'],
         board['y0'], board['y1'], board['z0'], board['z1']]
      end

      # 比较案例已存板件与本次板件（均归一化后）是否完全一致。
      def same_boards?(case_data, normalized)
        old = normalize_boards(case_data['boards'], case_data['origin'] || [0.0, 0.0, 0.0])
        old.map { |board| board_signature(board) }.sort ==
          normalized.map { |board| board_signature(board) }.sort
      end

      def normalize_boards(boards, origin)
        origin_x, origin_y, origin_z = origin
        boards.map do |board|
          board.merge(
            'x0' => board['x0'].to_f - origin_x.to_f,
            'x1' => board['x1'].to_f - origin_x.to_f,
            'y0' => board['y0'].to_f - origin_y.to_f,
            'y1' => board['y1'].to_f - origin_y.to_f,
            'z0' => board['z0'].to_f - origin_z.to_f,
            'z1' => board['z1'].to_f - origin_z.to_f
          )
        end
      end
    end
  end
end
