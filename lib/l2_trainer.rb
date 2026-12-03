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
          'changes' => Array(report['diff']).map { |entry| change_entry(entry, trace) },
          'board_counts' => {
            'generated' => report.dig('cabinets', 'generated', 'boards')&.length,
            'corrected' => report.dig('cabinets', 'corrected', 'boards')&.length
          }
        }
        sample['capture'] = report['capture'] if report['capture']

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

      def change_entry(entry, trace)
        fields = Array(entry['changes']).each_with_object({}) do |item, hash|
          hash[item['field']] = [item['from'], item['to']]
        end
        {
          'action' => entry['type'],
          'name' => entry['name'].to_s,
          'fields' => fields,
          'source' => source_for(entry, trace)
        }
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
        groups = {}
        Array(data['samples']).each do |sample|
          Array(sample['changes']).each do |change|
            fields = change['fields'].keys.sort.join(',')
            fields = '-' if fields.empty?
            key = "#{change['action']}:#{change['name'].empty? ? '(空名)' : change['name']}:#{fields}"
            (groups[key] ||= []) << { sample: sample, change: change }
          end
        end

        rules = groups.map do |pattern, items|
          values = items.map { |item| item[:sample]['conditions'] }
          sources = items.map { |item| item[:change]['source'] }.compact.uniq
          {
            'pattern' => pattern,
            'count' => items.length,
            'confidence' => confidence_for(items.length, sources),
            'conditions' => common_values(values),
            'field_changes' => items.first[:change]['fields'],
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
