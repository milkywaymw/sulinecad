# frozen_string_literal: true

require 'json'
require 'time'
require 'tmpdir'
require_relative 'threshold_learner'
require_relative 'rule_engine'

module Sulinecad
  # L2 学习流程：把「纠正报告 + 生成依据记录」转成可统计的训练样本，
  # 再按差异模式学出可解释的规则候选和阈值。
  #
  # 与旧 ThresholdLearner.samples_from_case 的区别：旧方法只有最终结果，无法反推
  # 判断条件；这里样本带生成当时的判定数值（来自 GenerationTrace），
  # 所以能知道「哪个条件下人工改了哪块板」。
  module L2Trainer
    PATH = File.expand_path('../sulinecad_corrections.json', __dir__)
    FIELD_INDEX = { 'x0' => 0, 'y0' => 1, 'z0' => 2, 'x1' => 3, 'y1' => 4, 'z1' => 5 }.freeze
    # 同一块板允许的最大位移；超过就算「删一块 + 加一块」，避免把无关板件错配。
    MOVE_LIMIT_MM = 800.0

    class << self
      attr_writer :path

      def path
        @path || PATH
      end

      def load
        return { 'schema' => 1, 'samples' => [] } unless File.exist?(path)
        data = JSON.parse(File.read(path, encoding: 'UTF-8'))
        data['samples'] ||= []
        data
      rescue StandardError => e
        warn "Sulinecad: L2 样本库读取失败 (#{e.message})"
        { 'schema' => 1, 'samples' => [] }
      end

      def save(data)
        File.write(path, JSON.pretty_generate(data), encoding: 'UTF-8')
        data
      end

      # 从模型里找报告对应的生成柜体实例，读回它的生成依据记录。
      def trace_for(report)
        name = report.dig('cabinets', 'generated', 'name')
        return nil unless name
        model = Sketchup.active_model
        return nil unless model
        instance = model.entities.grep(Sketchup::ComponentInstance).find do |entity|
          entity.name == name || entity.definition.name == name
        end
        instance && Sulinecad::GenerationTrace.respond_to?(:read) ?
          Sulinecad::GenerationTrace.read(instance) : nil
      end

      # 导入一份纠正报告；trace 省略时自动从模型查找。
      def import(report, trace = nil)
        return nil unless report.is_a?(Hash)
        trace ||= trace_for(report)
        data = load
        signature = report.dig('source', 'signature')
        existing = signature && data['samples'].find { |sample| sample['signature'] == signature }

        conditions = if trace && trace['decisions'] && trace['decisions'].first
                       trace['decisions'].first['values'] || {}
                     else
                       infer_conditions(report)
                     end

        sample = {
          'id' => existing ? existing['id'] : (data['samples'].length + 1),
          'source_name' => report.dig('source', 'name'),
          'signature' => signature,
          'imported_at' => Time.now.iso8601,
          'report_version' => report['version'],
          'method' => trace && trace['context'] ? trace['context']['method'] : nil,
          'conditions' => conditions,
          'metrics' => metrics_from(report),
          'changes' => Array(report['diff']).map { |entry| change_entry(entry, trace) },
          'board_counts' => {
            'generated' => report.dig('cabinets', 'generated', 'boards')&.length,
            'corrected' => report.dig('cabinets', 'corrected', 'boards')&.length
          }
        }
        sample['capture'] = report['capture'] if report['capture']
        snapshot = snapshot_from(report)
        sample['snapshot'] = snapshot if snapshot

        if existing
          data['samples'][data['samples'].index(existing)] = sample
        else
          data['samples'] << sample
        end
        save(data)
        sample
      end

      # 从报告本身推断条件（没有 trace 时的兜底）。
      def infer_conditions(report)
        boards = Array(report.dig('cabinets', 'generated', 'boards'))
        xs = boards.flat_map { |b| [b['x0'].to_f, b['x1'].to_f] }
        settings = report['settings'] || {}
        {
          'outer_width_mm' => xs.empty? ? nil : (xs.max - xs.min).round(2),
          'depth_mm' => settings['depth_mm'],
          'thickness_mm' => settings['board_thickness_mm']
        }.reject { |_key, value| value.nil? }
      end

      # 报告里的柜体尺寸快照。归纳锚点表达式时用它换算 width/depth/height，
      # 所以样本必须留下这几个数，否则只能退回固定值。
      def metrics_from(report)
        boards = Array(report.dig('cabinets', 'generated', 'boards'))
        return nil if boards.empty?

        xs = boards.flat_map { |b| [b['x0'].to_f, b['x1'].to_f] }
        ys = boards.flat_map { |b| [b['y0'].to_f, b['y1'].to_f] }
        zs = boards.flat_map { |b| [b['z0'].to_f, b['z1'].to_f] }
        settings = report['settings'] || {}
        {
          'width_mm' => (xs.max - xs.min).round(2),
          'depth_mm' => (ys.max - ys.min).round(2),
          'height_mm' => (zs.max - zs.min).round(2),
          'thickness_mm' => (settings['board_thickness_mm'] || 18.0).to_f
        }
      end

      # 样本自带完整快照：源线框、生成/纠正后的板件、关键设置。
      # 有了它，纠正样本可以离线复算和回归，不依赖当时的模型或报告文件。
      SNAPSHOT_SETTINGS = %w[
        depth_mm board_thickness_mm thin_panel_material body_material
        use_cases tolerance_mm
      ].freeze

      def snapshot_from(report)
        wireframe = report['wireframe']
        cabinets = report['cabinets']
        return nil unless wireframe.is_a?(Hash) || cabinets.is_a?(Hash)

        {
          'wireframe' => {
            'segments_mm' => Array(wireframe && wireframe['segments_mm']),
            'faces_mm' => Array(wireframe && wireframe['faces_mm'])
          },
          'boards' => {
            'generated' => compact_boards(cabinets && cabinets.dig('generated', 'boards')),
            'corrected' => compact_boards(cabinets && cabinets.dig('corrected', 'boards'))
          },
          'settings' => snapshot_settings(report['settings'])
        }
      end

      def compact_boards(boards)
        Array(boards).filter_map do |board|
          next unless board.is_a?(Hash)

          compact = { 'name' => board['name'].to_s, 'material' => board['material'].to_s }
          compact['board_id'] = board['board_id'] unless board['board_id'].nil?
          %w[x0 y0 z0 x1 y1 z1].each do |face|
            compact[face] = board[face].to_f.round(2) unless board[face].nil?
          end
          compact
        end
      end

      def snapshot_settings(settings)
        return {} unless settings.is_a?(Hash)

        SNAPSHOT_SETTINGS.each_with_object({}) do |key, out|
          out[key] = settings[key] unless settings[key].nil?
        end
      end

      def change_entry(entry, trace)
        fields = Array(entry['changes']).each_with_object({}) do |item, hash|
          hash[item['field']] = [item['from'], item['to']]
        end
        {
          'action' => entry['type'],
          'name' => entry['name'].to_s,
          'fields' => fields,
          'geometry' => geometry_of(entry['generated'] || entry['board']),
          'source' => source_for(entry, trace)
        }
      end

      # 生成时这块板的坐标（毫米）。归纳选择器 / 锚点时用来定位是哪一块板，
      # 没有它就只能按板名匹配，一个柜里多块同名板会被一起改。
      def geometry_of(board)
        return nil unless board.is_a?(Hash)

        %w[x0 x1 y0 y1 z0 z1].each_with_object({}) do |face, out|
          value = board[face]
          return nil if value.nil?

          out[face] = value.to_f.round(2)
        end
      end

      # 先用改动前的 bounds 字段匹配（空名板也能定位），再回退到板件名。
      # diff 只列出变化字段，所以这里按已有字段逐项比对。
      def source_for(entry, trace)
        return nil unless trace
        boards = Array(trace['boards'])
        wanted = generated_bounds(entry)
        unless wanted.empty?
          match = boards.find do |board|
            values = Array(board['bounds_mm']).map(&:to_f)
            next false unless values.length == 6
            wanted.all? { |field, value| (values[FIELD_INDEX[field]] - value).abs <= 0.05 }
          end
          return match['source'] if match
        end
        match = boards.find { |board| board['name'].to_s == entry['name'].to_s }
        match && match['source']
      end

      # 从 diff 的 changes 里取「生成时」的 bounds 字段（from 值）。
      def generated_bounds(entry)
        Array(entry['changes']).each_with_object({}) do |change, values|
          field = change['field'].to_s
          values[field] = change['from'].to_f if FIELD_INDEX.key?(field)
        end
      end

      # 模型里找不到生成实例时，用报告里的生成板件清单造一份最小记录。
      def trace_from_report(report)
        boards = Array(report.dig('cabinets', 'generated', 'boards')).map do |board|
          {
            'name' => board['name'].to_s,
            'bounds_mm' => %w[x0 y0 z0 x1 y1 z1].map { |key| board[key].to_f.round(2) },
            'source' => nil
          }
        end
        {
          'version' => report['version'],
          'context' => {
            'method' => 'rules',
            'source_name' => report.dig('source', 'name')
          },
          'decisions' => [{ 'rule' => 'inferred', 'values' => infer_conditions(report) }],
          'boards' => boards,
          'rules' => []
        }
      end

      # 菜单入口：选择报告 JSON，导入并重新学习。
      def import_interactive
        return UI.messagebox('请先打开一个 SketchUp 模型。') if Sketchup.active_model.nil?
        dir = begin
          Settings.cache_dir
        rescue StandardError
          Dir.tmpdir
        end
        path = UI.openpanel('选择纠正报告 JSON', dir, 'JSON|*.json||')
        return if path.nil?
        report = JSON.parse(File.read(path, encoding: 'UTF-8'))
        trace = trace_for(report) || trace_from_report(report)
        sample = import(report, trace)
        learn
        UI.messagebox("已导入样本 ##{sample['id']}：#{sample['source_name']}\n\n#{summary}")
      rescue StandardError => e
        UI.messagebox("L2 导入失败：#{e.message}")
      end

      # 菜单入口：选中被手动改过的生成柜体，与生成记录对比并记样本。
      # 不用导出报告：直接拿实例属性里的生成依据当基准。
      def capture_interactive
        model = Sketchup.active_model
        return UI.messagebox('请先打开一个 SketchUp 模型。') if model.nil?

        instance = selected_generated(model)
        if instance.nil?
          return UI.messagebox('请先选中一个由 Sulinecad 生成、并且被你手动改过的柜体。')
        end

        report = capture_report(instance)
        if report.nil?
          return UI.messagebox('这个柜体没有生成记录，无法对比。')
        end
        if report['diff'].empty?
          return UI.messagebox('柜体和生成记录一致，没有可记录的改动。')
        end

        sample = import(report, Sulinecad::GenerationTrace.read(instance))
        learn
        UI.messagebox("已记录样本 ##{sample['id']}：#{sample['source_name']}\n" \
                      "改动 #{report['diff'].length} 处\n\n#{summary}")
      rescue StandardError => e
        UI.messagebox("L2 记录失败：#{e.message}")
      end

      def selected_generated(model)
        model.selection.to_a.find do |entity|
          entity.is_a?(Sketchup::ComponentInstance) && Sulinecad::GenerationTrace.read(entity)
        end
      end

      # 生成记录里的板件清单 vs 当前模型里的板件，产出与纠正报告同格式的 diff。
      # 约定与 CorrectionReport 一致：missing=改后有、生成时没有；extra=生成时有、改后没有。
      def capture_report(instance)
        trace = Sulinecad::GenerationTrace.read(instance)
        return nil unless trace

        generated = Array(trace['boards']).map do |board|
          board_record(board['name'], board['bounds_mm'])
        end
        corrected = current_boards(instance)
        {
          'version' => trace['version'],
          'source' => {
            'name' => trace.dig('context', 'source_name'),
            # 同一柜体反复记录时覆盖同一条样本，而不是越记越多。
            'signature' => capture_signature(trace, instance)
          },
          'settings' => {},
          'capture' => {
            'instance' => instance.name.to_s,
            'generated_at' => trace['generated_at']
          },
          'cabinets' => {
            'generated' => { 'name' => instance.name.to_s, 'boards' => generated },
            'corrected' => { 'name' => instance.name.to_s, 'boards' => corrected }
          },
          'diff' => board_diff(generated, corrected)
        }
      end

      # 同一次生成 + 同一个柜体定义算同一条样本，重复记录时覆盖。
      def capture_signature(trace, instance)
        ['capture', trace['generated_at'], trace.dig('context', 'source_name'),
         instance.definition.name.to_s].join('|')
      end

      def current_boards(instance)
        instance.definition.entities.grep(Sketchup::Group).map do |group|
          board_record(group.name.to_s, mm_bounds(group))
        end
      end

      def board_record(name, bounds_mm)
        {
          'name' => name.to_s,
          'x0' => bounds_mm[0].to_f, 'y0' => bounds_mm[1].to_f, 'z0' => bounds_mm[2].to_f,
          'x1' => bounds_mm[3].to_f, 'y1' => bounds_mm[4].to_f, 'z1' => bounds_mm[5].to_f
        }
      end

      def mm_bounds(group)
        bounds = group.bounds
        [bounds.min.x, bounds.min.y, bounds.min.z,
         bounds.max.x, bounds.max.y, bounds.max.z].map do |value|
          (value * Sulinecad::MM_PER_INCH).round(2)
        end
      end

      # 同名 + 最近中心配对；超出位移上限算删/加，不硬配。
      def board_diff(generated, corrected)
        remaining = generated.dup
        entries = []
        corrected.each do |current|
          pool = remaining.select { |board| board['name'] == current['name'] }
          match = pool.min_by { |board| center_distance(board, current) }
          if match && center_distance(match, current) <= MOVE_LIMIT_MM
            remaining.delete(match)
            changes = field_changes(match, current)
            next if changes.empty?
            entries << { 'type' => 'changed', 'name' => current['name'], 'changes' => changes }
          else
            entries << { 'type' => 'missing', 'name' => current['name'], 'board' => current,
                         'reason' => '改后有、生成时没有' }
          end
        end
        remaining.each do |board|
          entries << { 'type' => 'extra', 'name' => board['name'], 'board' => board,
                       'reason' => '生成时有、改后没有' }
        end
        entries
      end

      def center_distance(a, b)
        dx = (a['x0'].to_f + a['x1'].to_f) / 2.0 - (b['x0'].to_f + b['x1'].to_f) / 2.0
        dy = (a['y0'].to_f + a['y1'].to_f) / 2.0 - (b['y0'].to_f + b['y1'].to_f) / 2.0
        dz = (a['z0'].to_f + a['z1'].to_f) / 2.0 - (b['z0'].to_f + b['z1'].to_f) / 2.0
        Math.sqrt(dx * dx + dy * dy + dz * dz)
      end

      def field_changes(from, to)
        FIELD_INDEX.keys.filter_map do |field|
          before = from[field].to_f
          after = to[field].to_f
          next if (before - after).abs <= 0.05
          { 'field' => field, 'from' => before.round(2), 'to' => after.round(2) }
        end
      end

      # 按差异模式分组统计，输出规则候选与置信度。
      def learn
        data = load
        samples = Array(data['samples'])
        groups = {}
        samples.each do |sample|
          Array(sample['changes']).each do |change|
            fields = change['fields'].keys.sort.join(',')
            fields = '-' if fields.empty?
            key = "#{change['action']}:#{change['name'].empty? ? '(空名)' : change['name']}:#{fields}"
            (groups[key] ||= []) << { sample: sample, change: change }
          end
        end

        global = global_features(samples)
        rules = groups.map do |pattern, items|
          values = items.map { |item| item[:sample]['conditions'] }
          sources = items.map { |item| item[:change]['source'] }.compact.uniq
          {
            'pattern' => pattern,
            'count' => items.length,
            'confidence' => confidence_for(items.length, sources),
            'conditions' => discriminative_conditions(values, global, samples.length),
            'field_changes' => items.first[:change]['fields'],
            'anchored' => anchored_fields(items),
            'board_where' => board_where(items),
            'board_geometry' => items.first[:change]['geometry'],
            'board_anchored' => board_anchored(items),
            'sources' => sources
          }
        end.sort_by { |rule| -rule['count'] }

        result = {
          'learned_at' => Time.now.iso8601,
          'sample_count' => Array(data['samples']).length,
          'rules' => rules
        }
        save(data.merge('learning' => result))
        Sulinecad::RuleEngine.auto_review(result) if defined?(Sulinecad::RuleEngine)
        result
      end

      # 置信度只用于排序和提示，不自动改代码：
      # 同模式 ≥3 次算 medium，≥5 次且来源一致算 high。
      def confidence_for(count, sources)
        return 'high' if count >= 5 && sources.length <= 1
        return 'medium' if count >= 3
        'low'
      end

      # 各组条件里保持不变的值；变化的列出来供人工判断。
      def common_values(condition_list)
        return {} if condition_list.empty?
        keys = condition_list.flat_map(&:keys).uniq
        keys.each_with_object({}) do |key, out|
          values = condition_list.map { |hash| hash[key] }.compact
          next if values.empty?
          out[key] = values.uniq.length == 1 ? values.first : values.uniq
        end
      end

      # 整个样本库里每个特征出现过哪些值，用来判断某个条件有没有区分度。
      def global_features(samples)
        samples.each_with_object({}) do |sample, out|
          conditions = sample['conditions']
          next unless conditions.is_a?(Hash)

          conditions.each do |key, value|
            next if value.nil? || value.is_a?(Array)

            (out[key.to_s] ||= []) << value
          end
        end.transform_values(&:uniq)
      end

      # 只保留「在组内恒定、且在整个样本库里会变化」的条件。
      # 全库都一样的特征（比如 wide_ratio 默认值）不区分任何柜子，留着只会让规则更难命中。
      # 样本少于 3 个时无法判断区分度，保持原样。
      def discriminative_conditions(condition_list, global, sample_count)
        common = common_values(condition_list)
        return common if sample_count < 3

        common.select do |key, value|
          next false if value.is_a?(Array)

          seen = global[key.to_s]
          seen.nil? || seen.length > 1
        end
      end

      # 补板规则需要整块板的六个面，全部尝试归纳成锚点表达式。
      def board_anchored(items)
        geometry = items.first[:change]['geometry']
        return {} unless geometry.is_a?(Hash)

        %w[x0 x1 y0 y1 z0 z1].each_with_object({}) do |face, out|
          pairs = items.filter_map do |item|
            geom = item[:change]['geometry']
            metrics = item[:sample]['metrics']
            next if geom.nil? || metrics.nil? || geom[face].nil?

            [geom[face].to_f, metrics]
          end
          next unless pairs.length == items.length && pairs.length.positive?

          expression = common_anchor(pairs, face)
          out[face] = expression if expression
        end
      end

      # 每个面可以吸附的锚点。只放生成端确实提供、且能由柜体尺寸算出来的锚点；
      # 归纳不出就留空，由 RuleEngine 退回 fixed(...) 并标记需人工复核。
      ANCHOR_BASES = {
        'x0' => %w[outer_x0 outer_x1 t],
        'x1' => %w[outer_x0 outer_x1 t],
        'y0' => %w[front back],
        'y1' => %w[front back],
        'z0' => %w[floor top t],
        'z1' => %w[floor top t]
      }.freeze
      # 锚点偏移超过这个值就认为不是同一个构造关系，宁可不归纳。
      ANCHOR_OFFSET_LIMIT_MM = 200.0

      # 把同一组样本里被修改的字段归纳成锚点表达式。
      # 只有所有样本都能用「同一个锚点 + 同一个偏移」表示时才输出，
      # 这样规则换柜体尺寸后仍然成立。
      def anchored_fields(items)
        changed = items.first[:change]['fields']
        return {} unless changed.is_a?(Hash)

        changed.each_key.each_with_object({}) do |field, out|
          pairs = items.filter_map do |item|
            value = to_mm(item[:change]['fields'][field])
            metrics = item[:sample]['metrics']
            next if value.nil? || metrics.nil?

            [value, metrics]
          end
          next unless pairs.length == items.length

          expression = common_anchor(pairs, field)
          out[field.to_s] = expression if expression
        end
      end

      # 用生成时的板件坐标定位「是哪一块板」，写成锚点表达式。
      # 被修改的面不参与定位，否则条件会把要改的值锁死。
      def board_where(items)
        changed = items.first[:change]['fields'].keys.map(&:to_s)
        %w[x0 x1 y0 y1 z0 z1].each_with_object([]) do |face, out|
          next if changed.include?(face)

          pairs = items.filter_map do |item|
            geometry = item[:change]['geometry']
            metrics = item[:sample]['metrics']
            next if geometry.nil? || metrics.nil? || geometry[face].nil?

            [geometry[face].to_f, metrics]
          end
          next unless pairs.length == items.length && pairs.length.positive?

          expression = common_anchor(pairs, face)
          out << { 'field' => face, 'op' => 'eq', 'value' => expression } if expression
        end
      end

      def to_mm(pair)
        case pair
        when Array then pair[1]
        when Hash then pair['to']
        else pair
        end&.to_f
      end

      def common_anchor(pairs, face)
        bases = ANCHOR_BASES[face.to_s]
        return nil if bases.nil? || pairs.empty?

        best = nil
        bases.each do |base|
          next if anchor_value(base, pairs.first[1]).nil?

          deltas = pairs.map { |value, metrics| value.to_f - anchor_value(base, metrics) }
          next unless deltas.all? { |delta| (delta - deltas.first).abs <= 0.05 }

          delta = deltas.first.round(2)
          next if delta.abs > ANCHOR_OFFSET_LIMIT_MM

          score = [delta.abs, base]
          best = [score, base, delta] if best.nil? || (score <=> best[0]).negative?
        end
        return nil if best.nil?

        _, base, delta = best
        thickness = pairs.first[1]['thickness_mm'].to_f
        "#{base}#{Sulinecad::BoardRelations.offset_expression(delta, thickness)}"
      end

      def anchor_value(base, metrics)
        case base
        when 'outer_x0', 'front', 'floor' then 0.0
        when 'outer_x1' then metrics['width_mm'].to_f
        when 'back' then metrics['depth_mm'].to_f
        when 'top' then metrics['height_mm'].to_f
        when 't' then metrics['thickness_mm'].to_f
        end
      end

      def summary
        result = load['learning']
        return '尚未学习，请先 import + learn' unless result
        lines = ["样本 #{result['sample_count']} 份，规则候选 #{Array(result['rules']).length} 条"]
        Array(result['rules']).each do |rule|
          lines << "  [#{rule['confidence']}] #{rule['pattern']} ×#{rule['count']}"
          lines << "    条件=#{rule['conditions'].inspect}"
          lines << "    改动=#{rule['field_changes'].inspect} 来源=#{rule['sources'].inspect}"
          lines << "    建议：#{hint_for(rule['confidence'])}"
        end
        lines.join("\n")
      end

      def hint_for(confidence)
        case confidence
        when 'high' then '改代码并补回归用例'
        when 'medium' then '先用试算对比确认影响面'
        else '继续积累样本，暂不改规则'
        end
      end
    end
  end
end
