# frozen_string_literal: true

require 'timeout'
require_relative 'cad_source'
require_relative 'structure_cross_check'

module Sulinecad
  # 在 SketchUp 模型里批量跑「结构分析 ↔ 生成板件」交叉验证。
  #
  # 对每个 DWG 源组件：取线框 → 临时生成柜体 → 比对侧板分段与拼接位置 →
  # 立即删除临时柜体。模型最终保持原样（只多一次可撤销的生成/删除操作）。
  module StructureCrossCheckRunner
    # 单个柜体立面通常几十条边。超过上限的多半是整图平面图，不是柜体，
    # 直接跳过。这是**语义**门槛，不是性能门槛：v1.52.0 起闭合面遍历用
    # 网格索引，2919 条边实测 0.9s，几千条边也能跑。
    MAX_SEGMENTS = 400
    TIMEOUT_SECONDS = 30

    class << self
      # 返回 [{ name:, segments:, ok:, issues:, sides:, counts:, error:, message: }]
      def run(model = Sketchup.active_model, settings_override: { 'use_cases' => false }, &progress)
        return [] if model.nil?

        before = model.definitions.to_a
        definitions = source_definitions(model)
        results = []
        definitions.each_with_index do |definition, index|
          progress&.call(index, definitions.length, definition.name)
          results << check_definition(model, definition, settings_override)
        end
        results
      ensure
        purge_added_definitions(model, before) if model && before
      end

      # 临时柜体连同它内部的 Group 定义会在 Definitions 里留下未使用的定义。
      # 只清理本次新增、且已无实例的定义，不动用户原有的定义。
      def purge_added_definitions(model, before)
        (model.definitions.to_a - before).each do |definition|
          model.definitions.remove(definition) if definition.valid? && definition.instances.empty?
        rescue StandardError => e
          DebugLog.log("cross check purge failed: #{e.message}")
        end
      end

      # 有选择集时只验证选中的源，否则验证模型里所有 CAD 来源定义。
      #
      # 来源判定统一走 `CadSource`：新导入的根定义已改名为 CAD 块名（不再含
      # `.dwg`），只靠名称会漏掉；旧数据仍靠名称里的 dwg 兼容。
      # 边线数按**递归**统计，根定义只有嵌套块时也能识别。
      MIN_SOURCE_EDGES = 4

      def source_definitions(model)
        selection = model.selection.to_a
        selected = selection.filter_map do |entity|
          definition = entity.respond_to?(:definition) ? entity.definition : nil
          definition if definition && CadSource.definition_source?(definition)
        end
        return selected.uniq unless selected.empty?

        model.definitions.select do |definition|
          CadSource.definition_source?(definition) &&
            LoopFinder.collect_edges(definition.entities, nil, []).length >= MIN_SOURCE_EDGES
        end
      end

      def check_definition(model, definition, settings_override)
        segments = []
        LoopFinder.collect_edges(definition.entities, nil, segments)
        item = { name: definition.name, segments: segments.length }
        return item.merge(ok: true, issues: []) if segments.length < MIN_SOURCE_EDGES
        if segments.length > MAX_SEGMENTS
          return item.merge(ok: nil, skipped: 'source_too_large',
                            message: "线框 #{segments.length} 条边，超过 #{MAX_SEGMENTS}，跳过")
        end

        Timeout.timeout(TIMEOUT_SECONDS) do
          result = Sulinecad.generate(segments, settings_override)
          instance = Array(result[:instances]).first
          unless instance
            return item.merge(ok: nil, skipped: 'not_generated', message: result[:message].to_s)
          end

          begin
            boards = CaseLibrary.boards_from_entity(instance)
            mm = segments.map do |a, b|
              [[a[0] * MM_PER_INCH, a[1] * MM_PER_INCH],
               [b[0] * MM_PER_INCH, b[1] * MM_PER_INCH]]
            end
            checked = StructureCrossCheck.check(mm, boards)
            item.merge(
              ok: checked['ok'],
              issues: checked['issues'],
              sides: checked['sides'],
              counts: checked['analyzer_counts'],
              boards: boards.length
            )
          ensure
            erase_instance(model, instance)
          end
        end
      rescue Timeout::Error
        item.merge(ok: nil, skipped: 'timeout',
                   message: "分析超时（>#{TIMEOUT_SECONDS}s），已跳过")
      rescue StandardError => e
        item.merge(ok: nil, error: "#{e.class}: #{e.message}")
      end

      def erase_instance(model, instance)
        definition = instance.definition
        instance.erase!
        model.definitions.remove(definition) if definition && definition.instances.empty?
      rescue StandardError => e
        DebugLog.log("cross check cleanup failed: #{e.message}")
      end

      # 汇总文本：总数 / 通过 / 不一致 / 跳过 / 生成失败。
      def summary(results)
        passed = results.count { |item| item[:ok] == true }
        failed = results.count { |item| item[:ok] == false }
        skipped = results.count { |item| item[:ok].nil? }
        lines = ["结构交叉验证：#{results.length} 个来源，通过 #{passed}，" \
                 "不一致 #{failed}，跳过 #{skipped}"]
        results.select { |item| item[:ok] == false }.each do |item|
          lines << "#{item[:name]}：#{item[:issues].length} 处"
          item[:issues].first(3).each { |issue| lines << "  - #{issue['message']}" }
        end
        results.select { |item| item[:ok].nil? }.each do |item|
          lines << "跳过 #{item[:name]}：#{item[:message] || item[:error]}"
        end
        lines.join("\n")
      end
    end
  end
end
