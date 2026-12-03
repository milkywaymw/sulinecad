# frozen_string_literal: true

# M3-1 逐板 A/B：同一批真实 CAD 来源，分别在
#   use_structural_graph = false / true 下生成，逐板比较包围盒与名称。
#
# 在 SketchUp Ruby 控制台执行：
#   load '<项目目录>/tools/structural_graph_ab.rb'
#   result = Sulinecad::StructuralGraphAB.run
#
# 只做只读比较：临时柜体生成后立即删除，不改动模型里的原始对象。

module Sulinecad
  module StructuralGraphAB
    MM = 25.4
    MIN_EDGES = 4
    MAX_EDGES = 1500

    class << self
      def run(model = Sketchup.active_model, settings_override = {}, from: 0, to: nil)
        base = Settings.load.merge('use_cases' => false).merge(settings_override)
        all_sources = StructureCrossCheckRunner.source_definitions(model)
        sources = all_sources[from..(to || all_sources.length - 1)] || []
        changed = []
        compared = 0
        skipped = 0
        errors = []

        sources.each do |definition|
          result = compare_definition(definition, base)
          case result[:status]
          when :compared
            compared += 1
            changed << result if result[:different]
          when :skipped
            skipped += 1
          when :error
            errors << result
          end
        end

        {
          'range' => [from, to || all_sources.length - 1],
          'total_sources' => all_sources.length,
          'sources' => sources.length,
          'compared' => compared,
          'skipped' => skipped,
          'changed' => changed.length,
          'errors' => errors,
          'changed_sources' => changed
        }
      end

      # 只比较一个定义，返回 { status:, name:, edges:, off:, on:, only_off:, only_on: }
      def compare_definition(definition, base)
        edges = []
        LoopFinder.collect_edges(definition.entities, nil, edges)
        return { status: :skipped, name: definition.name.to_s, edges: edges.length } if edges.length < MIN_EDGES || edges.length > MAX_EDGES

        # collect_edges 返回 SketchUp 英寸坐标；生成端要的就是英寸，直接沿用。
        # 只有结构分析端需要毫米，单独换算，避免整条链路缩放到 1/25.4。
        segments = edges
        faces = LoopFinder.find_faces(segments, base['tolerance_mm'].to_f / MM)
        return { status: :skipped, name: definition.name.to_s, edges: edges.length } if faces.empty?

        off = build_rows(faces, segments, base, false)
        on = build_rows(faces, segments, base, true)
        only_off = off - on
        only_on = on - off
        {
          status: :compared,
          name: definition.name.to_s,
          edges: edges.length,
          off: off.length,
          on: on.length,
          different: !only_off.empty? || !only_on.empty?,
          only_off: only_off,
          only_on: only_on
        }
      rescue StandardError => e
        { status: :error, name: definition.name.to_s, error: "#{e.class}: #{e.message}" }
      end

      def build_rows(faces, segments, base, graph_on)
        settings = base.merge('use_structural_graph' => graph_on)
        instance = CabinetBuilder.build(faces, settings, [0.0, 0.0, 0.0], segments)
        return [] if instance.nil?

        rows = instance.definition.entities.grep(Sketchup::Group).map do |group|
          bounds = group.bounds
          [
            group.name.to_s,
            (bounds.min.x * MM).round(1), (bounds.max.x * MM).round(1),
            (bounds.min.y * MM).round(1), (bounds.max.y * MM).round(1),
            (bounds.min.z * MM).round(1), (bounds.max.z * MM).round(1)
          ]
        end
        cleanup(instance)
        rows.sort_by { |row| [row[5], row[1], row[0]] }
      end

      def cleanup(instance)
        model = Sketchup.active_model
        name = instance.definition.name
        (instance.erase! rescue nil)
        definition = model.definitions.find { |item| item.name == name }
        (definition.erase! if definition && definition.instances.empty? rescue nil)
      rescue StandardError => e
        DebugLog.log("graph A/B cleanup failed: #{e.class}: #{e.message}")
      end
    end
  end
end
