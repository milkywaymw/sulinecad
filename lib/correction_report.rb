# frozen_string_literal: true

require 'json'
require 'time'
require 'tmpdir'
require 'fileutils'
require 'fiddle/import'
require_relative 'settings'
require_relative 'debug_log'
require_relative 'board_semantics'
require_relative 'loop_finder'
require_relative 'cad_source'
require_relative 'case_library'
require_relative 'correction_analyzer'
require_relative '../ui/correction_report_dialog'

module Sulinecad
  # 导出「纠正报告」：把源线框、插件生成柜体、人工纠正柜体做成一份结构化 JSON，
  # 直接交给 AI 分析差异并推断规则，省去手工探测模型。
  module CorrectionReport
    MM_PER_INCH = 25.4
    SCHEMA_VERSION = 1
    # 同名板件做几何配对时的最大中心距（mm）。超过就认为「不是同一块板」，
    # 报 missing/extra 而不是硬配成 changed：纠正件里多出一块与已有板完全相同的
    # 板（复制残留）时，否则会去抢远端同名板，把真实差异全搅乱（A_C8a4fcb18）。
    MATCH_LIMIT_MM = 600.0
    CF_UNICODETEXT = 13
    GMEM_MOVEABLE = 0x0002

    module Win32Clipboard
      extend Fiddle::Importer
      dlload 'user32.dll', 'kernel32.dll'
      extern 'int OpenClipboard(void*)'
      extern 'int EmptyClipboard()'
      extern 'void* SetClipboardData(unsigned int, void*)'
      extern 'int CloseClipboard()'
      extern 'void* GlobalAlloc(unsigned int, size_t)'
      extern 'void* GlobalLock(void*)'
      extern 'int GlobalUnlock(void*)'
    end

    class << self
      # 从当前选择集导出报告。默认弹窗确认；confirm: false 供程序化调用（测试）。
      def export(model = Sketchup.active_model, confirm: true)
        return error('请先打开一个 SketchUp 模型。') if model.nil?

        selection = model.selection.to_a
        source = find_source(selection)
        return error('未找到源线框。请选中 CAD 线框（定义名含 DWG 或带 CAD 来源标记）后再试。') if source.nil?

        candidates = selection.reject { |entity| entity.equal?(source) }
                              .select { |entity| has_boards?(entity) }
                              .sort_by { |entity| entity_id(entity).to_i }
        return error('请同时选中「生成柜体」和「纠正柜体」两个组件（共三个对象）。') if candidates.length != 2

        generated, corrected, direction = infer_direction(source, candidates, Settings.load)
        return finish_export(source, generated, corrected, direction) unless confirm

        gen_boards = CaseLibrary.boards_from_entity(generated)
        cor_boards = CaseLibrary.boards_from_entity(corrected)

        info = {
          source: source_display_name(source),
          generated: entity_name(generated), generated_id: entity_id(generated),
          generated_boards: gen_boards.length,
          generated_doors: BoardSemantics.door_count(gen_boards),
          corrected: entity_name(corrected), corrected_id: entity_id(corrected),
          corrected_boards: cor_boards.length,
          corrected_doors: BoardSemantics.door_count(cor_boards),
          direction: direction
        }
        CorrectionReportDialog.show(info) do |choice|
          next if choice.nil?

          swapped = choice == :swap
          gen, cor = swapped ? [corrected, generated] : [generated, corrected]
          chosen_direction = swapped ? direction.merge(status: 'swapped_by_user') : direction
          message = finish_export(source, gen, cor, chosen_direction)
          Sketchup.set_status_text(message)
          UI.messagebox(message)
        end
        '已在确认窗口中显示识别结果，请选择确定或交换。'
      rescue StandardError => e
        DebugLog.log("CorrectionReport FAILED: #{e.message}")
        error("导出失败：#{e.message}")
      end

      # 真正生成报告、写文件、复制剪贴板。
      def finish_export(source, generated, corrected, direction)
        report = build_report(source, generated, corrected, Settings.load, direction: direction)
        json = JSON.pretty_generate(report)
        path = write_file(json)
        copied = copy_to_clipboard(json)
        DebugLog.log("CorrectionReport: exported #{path} " \
                     "diff=#{report[:diff].length} clipboard=#{copied} " \
                     "direction=#{direction && direction[:status]}")
        "已导出纠正报告（差异 #{report[:diff].length} 条）：\n#{path}" \
          "\n#{copied ? '已复制到剪贴板，可直接粘贴给 AI。' : '剪贴板复制失败，请手动打开文件。'}"
      end

      def error(message)
        "纠正报告未导出：#{message}"
      end

      # 纯数据构建，便于单元测试（不依赖 UI）。
      def build_report(source, generated, corrected, settings, swapped: false, direction: nil)
        segments = []
        definition = source.respond_to?(:definition) ? source.definition : source
        LoopFinder.collect_edges(definition.entities, nil, segments)
        tol = settings['tolerance_mm'].to_f / MM_PER_INCH
        faces = LoopFinder.find_faces(segments, tol)

        gen_boards = CaseLibrary.boards_from_entity(generated)
        cor_boards = CaseLibrary.boards_from_entity(corrected)
        diff = diff_boards(gen_boards, cor_boards)
        analysis = CorrectionAnalyzer.classify(diff, settings)
        direction_info = direction || {
          status: swapped ? 'swapped' : 'entity_id',
          confidence: nil,
          evidence: '未做方向推断，沿用 entityID 升序'
        }

        {
          schema: SCHEMA_VERSION,
          exported_at: Time.now.iso8601,
          version: (defined?(VERSION) ? VERSION : nil),
          source: {
            name: source_display_name(source),
            entity_id: entity_id(source),
            signature: CaseLibrary.signature_from_segments(segments)
          },
          settings: settings,
          wireframe: {
            segments_mm: segments.map { |a, b| [point_mm(a), point_mm(b)] },
            faces_mm: faces.map { |face| face.map { |point| point_mm(point) } }
          },
          cabinets: {
            generated: cabinet_info(generated, gen_boards),
            corrected: cabinet_info(corrected, cor_boards)
          },
          diff: diff,
          analysis: analysis.merge(direction: direction_info),
          hints: {
            direction: 'diff 描述从 generated（插件生成）到 corrected（人工纠正）的变化',
            selection_order: '请按「源线框 → 生成柜体 → 纠正柜体」的顺序选中三个对象',
            direction_basis: direction_info[:evidence],
            direction_status: direction_info[:status],
            direction_confidence: direction_info[:confidence],
            stale_warning: direction_info[:stale],
            swapped_by_user: swapped || direction_info[:status] == 'swapped_by_user',
            suggested_files: %w[lib/cabinet_builder.rb test/test_plugin.rb test.skp],
            related_code: related_code(gen_boards, cor_boards),
            note: '请判断每条差异是通用规则（默认全局应用）还是一次性案例，不要直接把所有纠正都写成规则。'
          }
        }
      end

      # 对比两份板件清单，输出类型化的差异条目。
      def diff_boards(generated, corrected)
        gen_by_id = index_by_id(generated)
        cor_by_id = index_by_id(corrected)
        used = {}
        entries = []

        corrected.each do |cb|
          gb = (cb['board_id'] && gen_by_id[cb['board_id'].to_s]) || match_by_geometry(cb, generated, used)
          if gb.nil?
            entries << { type: 'missing', name: cb['name'], board_id: cb['board_id'],
                         board: cb, reason: '纠正后有、生成时没有' }
            next
          end
          used[gb.object_id] = true
          changes = field_changes(gb, cb)
          next if changes.empty?

          entries << { type: 'changed', name: cb['name'], board_id: cb['board_id'],
                       changes: changes, generated: gb }
        end

        generated.each do |gb|
          next if used[gb.object_id]
          next if cor_by_id.key?(gb['board_id'].to_s) && gb['board_id']

          entries << { type: 'extra', name: gb['name'], board_id: gb['board_id'],
                       board: gb, reason: '生成时有、纠正后没有' }
        end
        entries
      end

      # 用当前代码从源线框重新生成一份板件清单，作为判断方向的基准。
      # 生成 / 纠正两个柜体里，更接近重新生成结果的那个是 generated。
      def infer_direction(source, candidates, settings)
        first, second = candidates
        reference = regenerate_boards(source, settings)
        if reference.nil?
          return [first, second,
                  { status: 'entity_id', confidence: nil,
                    evidence: '无法重新生成，沿用 entityID 升序' }]
        end

        first_distance = structural_distance(reference, CaseLibrary.boards_from_entity(first))
        second_distance = structural_distance(reference, CaseLibrary.boards_from_entity(second))
        if first_distance == second_distance
          generated = first
          corrected = second
          status = 'ambiguous'
          confidence = 0.5
          evidence = "两个柜体与重新生成结果的距离相同（#{first_distance}/#{second_distance}），沿用 entityID 升序"
        elsif first_distance < second_distance
          generated = first
          corrected = second
          status = 'ok'
          confidence = confidence_for(first_distance, second_distance)
          evidence = "重新生成后，#{entity_name(first)} 更接近（#{first_distance} < #{second_distance}）"
        else
          generated = second
          corrected = first
          status = 'swapped'
          confidence = confidence_for(second_distance, first_distance)
          evidence = "重新生成后，#{entity_name(second)} 更接近（#{second_distance} < #{first_distance}），已自动交换"
        end

        best = [first_distance, second_distance].min
        stale = best > 3
        direction = {
          status: status,
          confidence: confidence,
          evidence: evidence,
          distance: { first: first_distance, second: second_distance },
          stale: stale
        }
        if stale
          direction[:warning] = "生成柜体与当前源线框已有 #{best} 处差异：源线框可能被改过，或纠正件基于旧线框"
        end
        [generated, corrected, direction]
      rescue StandardError => e
        DebugLog.log("CorrectionReport infer_direction failed: #{e.message}")
        [candidates[0], candidates[1],
         { status: 'entity_id', confidence: nil,
           evidence: "方向推断失败：#{e.message}，沿用 entityID 升序" }]
      end

      # 方向只关心结构：忽略柜深（y0/y1）差异，避免放置深度与当前设置不同时误判。
      def structural_distance(reference, candidate)
        diff_boards(reference, candidate).count do |entry|
          case entry[:type].to_s
          when 'missing', 'extra'
            true
          when 'changed'
            (entry[:changes] || []).any? { |change| !%w[y0 y1].include?(change[:field].to_s) }
          else
            true
          end
        end
      end

      def confidence_for(best, other)
        return 1.0 if best.zero?
        return 0.6 if other.zero?

        gap = (other - best).to_f / [other, 1].max
        (0.5 + gap * 0.5).round(2)
      end

      # 生成一个临时柜体，取完板件清单后立刻删掉，不污染用户模型。
      # 深度用「上次确认的深度」而不是设置里的 depth_mm：柜体是按上次深度生成的，
      # 设置项后来被改小时，用 depth_mm 会把整柜算成 200mm 深度差（A_C8a4fcb18 误判）。
      def regenerate_boards(source, settings)
        return nil unless defined?(Sulinecad::CabinetBuilder)

        if settings['last_depth_mm'].to_f.positive?
          settings = settings.merge('depth_mm' => settings['last_depth_mm'].to_f)
        end
        definition = source.respond_to?(:definition) ? source.definition : source
        segments = []
        LoopFinder.collect_edges(definition.entities, nil, segments)
        tol = settings['tolerance_mm'].to_f / MM_PER_INCH
        faces = LoopFinder.find_faces(segments, tol)
        return nil if faces.empty?

        instance = nil
        begin
          instance = build_reference_instance(faces, segments, settings, source)
          CaseLibrary.boards_from_entity(instance)
        ensure
          cleanup_instance(instance) if instance
        end
      end

      # 「重新生成」必须和正常生成走同一条路：案例命中时按案例回放，否则走规则。
      # 否则案例回放出来的柜体永远和参考结果不一致，方向判断会误判成 ambiguous。
      def build_reference_instance(faces, segments, settings, source)
        all_points = faces.flatten(1)
        shift_x = all_points.map { |point| point[0] }.min || 0.0
        shift_y = all_points.map { |point| point[1] }.min || 0.0
        cabinet_type = source.respond_to?(:definition) ? CabinetType.from_entity(source) : nil
        matched = settings['use_cases'] ? CaseLibrary.find(segments, settings, cabinet_type) : nil
        breakpoints = CaseLibrary.breakpoints_from_segments(segments)
        if matched
          CaseLibrary.build(matched, settings, [0.0, 0.0, 0.0], shift_x, shift_y, breakpoints)
        else
          CabinetBuilder.build(faces, settings, [0.0, 0.0, 0.0], segments)
        end
      end

      def cleanup_instance(instance)
        model = Sketchup.active_model
        definition = instance.definition
        instance.erase!
        model.definitions.remove(definition) if definition.instances.empty?
      rescue StandardError => e
        DebugLog.log("CorrectionReport cleanup_instance failed: #{e.message}")
      end

      private

      def find_source(selection)
        source = selection.find { |entity| CadSource.source?(entity) }
        source || selection.find { |entity| !has_boards?(entity) && has_edges?(entity) }
      end

      def has_boards?(entity)
        definition = entity.respond_to?(:definition) ? entity.definition : entity
        definition.respond_to?(:entities) && definition.entities.grep(Sketchup::Group).any?
      rescue StandardError
        false
      end

      def has_edges?(entity)
        definition = entity.respond_to?(:definition) ? entity.definition : entity
        definition.respond_to?(:entities) && definition.entities.grep(Sketchup::Edge).any?
      rescue StandardError
        false
      end

      def cabinet_info(entity, boards)
        { name: entity_name(entity), entity_id: entity_id(entity),
          door_count: BoardSemantics.door_count(boards), boards: boards }
      end

      def entity_name(entity)
        entity.respond_to?(:definition) ? entity.definition.name.to_s : entity.name.to_s
      end

      # 报告里显示 CAD 里的真实块名；旧数据的根定义名是 DWG 文件名，
      # 这里回退到嵌套块名（衣柜_...），避免报告全是 A_xxxx.dwg。
      def source_display_name(entity)
        definition = entity.respond_to?(:definition) ? entity.definition : entity
        CadSource.cad_block_name(definition) || entity_name(entity)
      end

      def entity_id(entity)
        entity.respond_to?(:entityID) ? entity.entityID : nil
      end

      def point_mm(point)
        [point[0], point[1], (point[2] || 0.0)].map { |value| (value.to_f * MM_PER_INCH).round(2) }
      end

      def index_by_id(boards)
        boards.each_with_object({}) do |board, hash|
          hash[board['board_id'].to_s] = board unless board['board_id'].nil?
        end
      end

      def match_by_geometry(board, boards, used)
        # 只在同一板件名内做几何匹配，避免把「中间横板」误配成「背板」
        # 而输出错误的 changed 而非 missing。
        candidates = boards.reject { |candidate| used[candidate.object_id] }
                           .select { |candidate| candidate['name'].to_s == board['name'].to_s }
        nearest = candidates.min_by { |candidate| centroid_distance(candidate, board) }
        return nil if nearest.nil?

        # 中心距过大说明不是同一块板（板件被复制 / 被换位置），
        # 硬配会把无关板写成 changed，还会把真正的同名板挤成 missing。
        limit = MATCH_LIMIT_MM**2
        centroid_distance(nearest, board) <= limit ? nearest : nil
      end

      def centroid_distance(a, b)
        %w[x y z].sum do |axis|
          ((a["#{axis}0"].to_f + a["#{axis}1"].to_f) / 2 -
           (b["#{axis}0"].to_f + b["#{axis}1"].to_f) / 2)**2
        end
      end

      def field_changes(from, to)
        %w[name material x0 y0 z0 x1 y1 z1].each_with_object([]) do |field, changes|
          before = from[field]
          after = to[field]
          same = %w[x0 y0 z0 x1 y1 z1].include?(field) ? before.to_f == after.to_f : before.to_s == after.to_s
          changes << { field: field, from: before, to: after } unless same
        end
      end

      def related_code(gen_boards, cor_boards)
        names = (gen_boards + cor_boards).map { |board| board['name'].to_s }.uniq.reject(&:empty?)
        path = File.expand_path('cabinet_builder.rb', __dir__)
        return [] unless File.file?(path)

        lines = File.readlines(path, encoding: 'UTF-8')
        names.flat_map do |name|
          lines.each_with_index.filter_map do |text, index|
            next unless text.include?(name)

            { file: 'lib/cabinet_builder.rb', line: index + 1, text: text.strip }
          end.first(4)
        end.first(24)
      end

      def write_file(json)
        dir = Settings.cache_dir
        FileUtils.mkdir_p(dir)
        path = File.join(dir, "sulinecad_correction_#{Time.now.strftime('%Y%m%d_%H%M%S')}.json")
        File.write(path, json, encoding: 'UTF-8')
        prune_files(File.join(dir, 'sulinecad_correction_*.json'), 20)
        path
      rescue StandardError => e
        DebugLog.log("CorrectionReport write failed: #{e.message}")
        File.join(Settings.cache_dir, 'sulinecad_correction_fallback.json')
      end

      def prune_files(pattern, keep)
        files = Dir.glob(pattern).select { |path| File.file?(path) }
        return if files.length <= keep

        files.sort_by { |path| File.mtime(path) }.first(files.length - keep).each do |path|
          File.delete(path) rescue nil
        end
      rescue StandardError => e
        DebugLog.log("CorrectionReport prune failed: #{e.message}")
      end

      def copy_to_clipboard(json)
        return false unless defined?(Win32Clipboard)

        bytes = (json + "\u0000").encode('UTF-16LE')
        handle = Win32Clipboard.GlobalAlloc(GMEM_MOVEABLE, bytes.bytesize)
        return false if handle.null?

        pointer = Win32Clipboard.GlobalLock(handle)
        return false if pointer.null?

        pointer[0, bytes.bytesize] = bytes
        Win32Clipboard.GlobalUnlock(handle)
        return false if Win32Clipboard.OpenClipboard(0).zero?

        Win32Clipboard.EmptyClipboard
        ok = !Win32Clipboard.SetClipboardData(CF_UNICODETEXT, handle).null?
        Win32Clipboard.CloseClipboard
        ok
      rescue StandardError => e
        DebugLog.log("CorrectionReport clipboard failed: #{e.message}")
        false
      end
    end
  end
end
