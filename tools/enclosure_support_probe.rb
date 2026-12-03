# frozen_string_literal: true

# M3-2 调研：用结构图的围合边界（enclosures.board_missing）去核对生成端
# 「门板行底部 / 短门上方」的承托板，看旧启发式漏补或误补了哪些来源。
#
# 只读：临时生成柜体后立即删除，不改模型。
#
# 在 SketchUp Ruby 控制台执行：
#   load '<项目目录>/tools/enclosure_support_probe.rb'
#   JSON.generate(Sulinecad::EnclosureSupportProbe.run(Sketchup.active_model, from: 0, to: 19))

module Sulinecad
  module EnclosureSupportProbe
    MM = 25.4
    MIN_EDGES = 4
    MAX_EDGES = 1500
    TOL_MM = 1.0

    class << self
      def run(model = Sketchup.active_model, settings_override = {}, from: 0, to: nil)
        base = Settings.load.merge('use_cases' => false).merge(settings_override)
        all_sources = StructureCrossCheckRunner.source_definitions(model)
        sources = all_sources[from..(to || all_sources.length - 1)] || []
        rows = []
        errors = []
        skipped = 0

        sources.each do |definition|
          result = scan_definition(definition, base)
          case result[:status]
          when :skipped then skipped += 1
          when :error then errors << result
          when :ok then rows << result unless result[:candidates].empty? && result[:vetoes].empty?
          end
        end

        {
          'range' => [from, to || all_sources.length - 1],
          'total_sources' => all_sources.length,
          'scanned' => sources.length,
          'skipped' => skipped,
          'errors' => errors,
          'rows' => rows,
          'candidate_sources' => rows.count { |row| !row[:candidates].empty? },
          'candidate_count' => rows.sum { |row| row[:candidates].length },
          'gap_sources' => rows.count { |row| row[:candidates].any? { |c| !c['generated'] } },
          'gap_count' => rows.sum { |row| row[:candidates].count { |c| !c['generated'] } },
          'veto_sources' => rows.count { |row| !row[:vetoes].empty? },
          'veto_count' => rows.sum { |row| row[:vetoes].length }
        }
      end

      def scan_definition(definition, base)
        edges = []
        LoopFinder.collect_edges(definition.entities, nil, edges)
        if edges.length < MIN_EDGES || edges.length > MAX_EDGES
          return { status: :skipped, name: definition.name.to_s, edges: edges.length }
        end

        segments = edges
        faces = LoopFinder.find_faces(segments, base['tolerance_mm'].to_f / MM)
        return { status: :skipped, name: definition.name.to_s, edges: edges.length } if faces.empty?

        segs_mm = edges.map do |a, b|
          [[a[0] * MM, a[1] * MM], [b[0] * MM, b[1] * MM]]
        end
        report = StructuralAnalyzer.analyze(segs_mm, depth_mm: base['depth_mm'].to_f)
        bounds = report.dig('input', 'bounds') || {}
        dx = bounds['x0'].to_f
        dy = bounds['y0'].to_f
        graph = report['graph'] || {}
        regions = region_index(report)

        instance = CabinetBuilder.build(faces, base.merge('use_structural_graph' => false),
                                        [0.0, 0.0, 0.0], segments)
        return { status: :skipped, name: definition.name.to_s, edges: edges.length } if instance.nil?

        boards = boards_of(instance)
        doors = door_boards(boards)
        horizontals = horizontal_boards(boards)
        candidates = []
        vetoes = []

        Array(graph['enclosures']).each do |enc|
          next unless %w[opening facade].include?(enc['type'])

          region = regions[enc['region']]
          next if region.nil?

          bbox = {
            'x0' => region['x0'].to_f - dx, 'x1' => region['x1'].to_f - dx,
            'y0' => region['y0'].to_f - dy, 'y1' => region['y1'].to_f - dy
          }
          missing = Array(enc['board_missing'])
          next if door_covered?(doors, bbox)
          # 下边界：下方是门板行 → 可能缺承托板（短门上沿）。
          if missing.include?('bottom')
            door_below = doors.any? do |door|
              (door[:z1] - bbox['y0']).abs <= TOL_MM && overlap?(door[:x0], door[:x1], bbox['x0'], bbox['x1'])
            end
            if door_below
              candidates << side_row('bottom', enc, bbox, definition).merge(
                'generated' => has_board?(horizontals, bbox['y0'], bbox['x0'], bbox['x1'])
              )
            end
          end
          # 上边界：上方是门板行 → 可能缺承托板（门板行底部 / 壁龛顶）。
          if missing.include?('top')
            door_above = doors.any? do |door|
              (door[:z0] - bbox['y1']).abs <= TOL_MM && overlap?(door[:x0], door[:x1], bbox['x0'], bbox['x1'])
            end
            if door_above
              candidates << side_row('top', enc, bbox, definition).merge(
                'generated' => has_board?(horizontals, bbox['y1'], bbox['x0'], bbox['x1'])
              )
            end
          end

          # 图里说这条边已有板，但生成端没有：旧启发式可能把细线当成板 / 或漏板。
          %w[bottom top].each do |side|
            next if missing.include?(side)

            boundary = side == 'bottom' ? bbox['y0'] : bbox['y1']
            vetoes << side_row(side, enc, bbox, definition) unless
              has_board?(horizontals, boundary, bbox['x0'], bbox['x1'])
          end
        end

        { status: :ok, name: definition.name.to_s, edges: edges.length,
          candidates: candidates, vetoes: vetoes }
      rescue StandardError => e
        { status: :error, name: definition.name.to_s, error: "#{e.class}: #{e.message}" }
      ensure
        cleanup(instance) if defined?(instance) && instance
      end

      def region_index(report)
        index = {}
        Array(report['facades']).each { |region| index["f#{region['face']}"] = region }
        Array(report['openings']).each { |region| index["o#{region['face']}"] = region }
        index
      end

      def side_row(side, enc, bbox, definition)
        {
          'source' => definition.name.to_s,
          'region' => enc['region'],
          'type' => enc['type'],
          'side' => side,
          'x0' => bbox['x0'].round(1), 'x1' => bbox['x1'].round(1),
          'y0' => bbox['y0'].round(1), 'y1' => bbox['y1'].round(1),
          'boards' => Array(enc.dig('sides', side, 'boards')).length,
          'handles' => Array(enc.dig('sides', side, 'handles')).length
        }
      end

      def boards_of(instance)
        instance.definition.entities.grep(Sketchup::Group).map do |group|
          bounds = group.bounds
          {
            name: group.name.to_s,
            x0: bounds.min.x * MM, x1: bounds.max.x * MM,
            y0: bounds.min.y * MM, y1: bounds.max.y * MM,
            z0: bounds.min.z * MM, z1: bounds.max.z * MM
          }
        end
      end

      # 前层门板：贴前平面、深度约一块板厚。格子薄板 / 空白名门板都算。
      def door_boards(boards)
        boards.select do |board|
          board[:y1] - board[:y0] <= 40.0 && board[:y0] <= 40.0
        end
      end

      def horizontal_boards(boards)
        boards.select do |board|
          board[:z1] - board[:z0] <= 40.0 && board[:y1] - board[:y0] > 40.0
        end
      end

      # 该区域已经被一块生成的门板完整盖住 → 它本身就是门板行，不是开放格。
      def door_covered?(doors, bbox)
        doors.any? do |door|
          (door[:z0] - bbox['y0']).abs <= TOL_MM &&
            (door[:z1] - bbox['y1']).abs <= TOL_MM &&
            (door[:x0] - bbox['x0']).abs <= TOL_MM &&
            (door[:x1] - bbox['x1']).abs <= TOL_MM
        end
      end

      def has_board?(horizontals, boundary, x0, x1)
        horizontals.any? do |board|
          ((board[:z0] - boundary).abs <= TOL_MM || (board[:z1] - boundary).abs <= TOL_MM) &&
            overlap?(board[:x0], board[:x1], x0, x1)
        end
      end

      def overlap?(a0, a1, b0, b1)
        [a1, b1].min - [a0, b0].max > TOL_MM
      end

      def cleanup(instance)
        model = Sketchup.active_model
        name = instance.definition.name
        (instance.erase! rescue nil)
        definition = model.definitions.find { |item| item.name == name }
        (definition.erase! if definition && definition.instances.empty? rescue nil)
      rescue StandardError => e
        DebugLog.log("enclosure probe cleanup failed: #{e.class}: #{e.message}")
      end
    end
  end
end
