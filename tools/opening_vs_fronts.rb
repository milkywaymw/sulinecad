# frozen_string_literal: true

# M3-2 调研：把结构分析端认出的「开放空间」和生成端实际补的前层薄板放在一起比，
# 找出两类真实分歧：
#   - opening-covered：分析说是开放空间，生成端却补了门板薄板（多补）；
#   - facade-uncovered：分析说是正面区域（门板行），生成端没补前层薄板（少补）。
#
# 只读：临时生成柜体后立即删除，不改模型。
#
# 在 SketchUp Ruby 控制台执行：
#   load '<项目目录>/tools/opening_vs_fronts.rb'
#   JSON.pretty_generate(Sulinecad::OpeningVsFronts.run(Sketchup.active_model))
# 也可以只跑一段：run(model, {}, from: 0, to: 19)

module Sulinecad
  module OpeningVsFronts
    MM = 25.4
    MIN_EDGES = 4
    MAX_EDGES = 1500
    # 门板薄板：前层、深度不超过两个板厚。
    FRONT_DEPTH_MM = 40.0
    COVER_RATIO = 0.6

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
          when :ok
            rows << result unless result[:openings].to_i.zero? && result[:facades].to_i.zero?
          end
        end

        {
          'range' => [from, to || all_sources.length - 1],
          'total_sources' => all_sources.length,
          'scanned' => sources.length,
          'skipped' => skipped,
          'errors' => errors,
          'rows' => rows,
          'mismatch_sources' => rows.count { |row| !row[:mismatch].empty? },
          'mismatch_count' => rows.sum { |row| row[:mismatch].length }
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

        openings = Array(report['openings']).map { |entry| shift_region(entry, dx, dy) }
        facades = Array(report['facades']).map { |entry| shift_region(entry, dx, dy) }
        fronts = build_fronts(faces, segments, base)

        mismatch = []
        openings.each do |opening|
          covered = coverage(opening, fronts)
          next if covered < COVER_RATIO

          mismatch << {
            'type' => 'opening-covered',
            'region' => region_row(opening),
            'covered' => covered.round(2)
          }
        end
        facades.each do |facade|
          next if facade['role'] == 'door' # 图层已标明门板的，生成端本来就该补；这里只找漏补
          next if coverage(facade, fronts) >= COVER_RATIO

          mismatch << {
            'type' => 'facade-uncovered',
            'region' => region_row(facade),
            'covered' => coverage(facade, fronts).round(2)
          }
        end

        {
          status: :ok,
          name: definition.name.to_s,
          edges: edges.length,
          openings: openings.length,
          facades: facades.length,
          fronts: fronts.length,
          mismatch: mismatch
        }
      rescue StandardError => e
        { status: :error, name: definition.name.to_s, error: "#{e.class}: #{e.message}" }
      end

      # 生成端前层薄板：临时建柜体，取前层（贴 Y=0）且深度不超过两板厚的 Group。
      def build_fronts(faces, segments, base)
        instance = CabinetBuilder.build(faces, base, [0.0, 0.0, 0.0], segments)
        return [] if instance.nil?

        rows = instance.definition.entities.grep(Sketchup::Group).filter_map do |group|
          bounds = group.bounds
          x0 = bounds.min.x * MM
          x1 = bounds.max.x * MM
          y0 = bounds.min.y * MM
          y1 = bounds.max.y * MM
          z0 = bounds.min.z * MM
          z1 = bounds.max.z * MM
          next if y1 - y0 > FRONT_DEPTH_MM
          next if y0 > FRONT_DEPTH_MM

          { 'x0' => x0, 'x1' => x1, 'y0' => z0, 'y1' => z1, 'name' => group.name.to_s }
        end
        cleanup(instance)
        rows
      end

      def cleanup(instance)
        model = Sketchup.active_model
        name = instance.definition.name
        (instance.erase! rescue nil)
        definition = model.definitions.find { |item| item.name == name }
        (definition.erase! if definition && definition.instances.empty? rescue nil)
      rescue StandardError => e
        DebugLog.log("opening scan cleanup failed: #{e.class}: #{e.message}")
      end

      # 区域被前层薄板覆盖的比例（按面积，多个薄板取并集近似：逐板求交集再并）。
      def coverage(region, fronts)
        area = region['width'].to_f * region['height'].to_f
        return 0.0 if area <= 0.0

        covered = 0.0
        fronts.each do |front|
          ix = [region['x1'].to_f, front['x1']].min - [region['x0'].to_f, front['x0']].max
          iy = [region['y1'].to_f, front['y1']].min - [region['y0'].to_f, front['y0']].max
          next if ix <= 0.0 || iy <= 0.0
          covered += ix * iy
        end
        [covered / area, 1.0].min
      end

      def shift_region(entry, dx, dy)
        {
          'type' => entry['type'], 'role' => entry['role'],
          'x0' => entry['x0'].to_f - dx, 'x1' => entry['x1'].to_f - dx,
          'y0' => entry['y0'].to_f - dy, 'y1' => entry['y1'].to_f - dy,
          'width' => entry['width'].to_f, 'height' => entry['height'].to_f
        }
      end

      def region_row(region)
        {
          'x0' => region['x0'].round(1), 'x1' => region['x1'].round(1),
          'y0' => region['y0'].round(1), 'y1' => region['y1'].round(1),
          'role' => region['role'], 'type' => region['type']
        }
      end
    end
  end
end
