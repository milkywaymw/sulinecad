# frozen_string_literal: true

require_relative 'loop_finder'
require_relative 'structural_graph'

module Sulinecad
  # 结构理解引擎 v1.0：把 CAD 正立面线框读成「板件 / 拼接 / 正面区域 / 开放空间」，
  # 而不是直接生成三维柜体。
  #
  # 独立、纯数据、不依赖 SketchUp，也不修改 CabinetBuilder。先用测试和回归验证
  # 它理解得对不对，之后再逐步接管旧的生成判断。
  #
  # 设计原则：
  #   1. 几何线条不等于板件；
  #   2. 闭合面不等于空间；
  #   3. 连续几何不等于同一块实体板；
  #   4. 同一条线可以具有不同的结构语义；
  #   5. 一个逻辑组件可以由多块实际板件拼接组成（BoardAssembly）。
  #
  # 输入：线段数组，每项支持
  #   { handle:, layer:, x1:, y1:, x2:, y2: }   或   [[x1, y1], [x2, y2]]
  # 单位：毫米，正立面坐标。
  #
  # 输出：见 #analyze 返回的 Hash（schema / input / normalized / boards /
  #       assemblies / facades / openings / counts / uncertainties）。
  module StructuralAnalyzer
    SCHEMA_VERSION = 1

    # 顶点/端点合并容差，以及「两条线是否共线」的判定容差。
    TOLERANCE_MM = 0.5
    # 正立面投影里，板件通常是一条窄带；超过这个宽度就不再当窄板。
    STRIP_MAX_MM = 80.0
    # 18mm 层板 + 余量；超过它的横带不再叫层板。
    SHELF_MAX_MM = 25.0
    # 窄带的长宽比门槛，避免把普通小矩形当板。
    ASPECT_MIN = 3.0
    MIN_STRIP_LENGTH_MM = 100.0
    # 侧板可能比 80mm 宽（端部变宽 / 见光侧加宽）；只要贴外框单侧边、
    # 宽度不超过总宽的这个比例，仍按侧板处理。
    SIDE_MAX_RATIO = 0.15

    # 图层语义（优先级：块名 → 图层 → 几何）。CAD 图层能直接说明「这是门板 /
    # 背板 / 板件」时，不再靠窄带启发式猜。匹配是宽松的：图层名里带关键词即可。
    LAYER_ROLES = [
      ['door', /门板|door/i],
      ['swing', /开门线|开向|swing/i],
      ['back', /背板|back/i],
      ['visible', /见光板|visible/i],
      ['panel', /板件|panel/i],
      ['hardware', /五金|hardware/i],
      ['frame', /范围框|范围填充|frame/i]
    ].freeze

    class << self
      # 主入口：线框 → 结构报告。
      def analyze(segments, options = {})
        all = dedupe(normalize(segments))
        return empty_report(options) if all.empty?

        # 开门线 / 五金 / 范围框是标注，不是结构线：不参与闭合面与板件识别，
        # 否则门扇会被开门线切成三角形，范围框会被当成柜体外框。
        annotations = all.select { |seg| annotation_layer?(seg[:layer]) }
        segs = all - annotations
        return empty_report(options) if segs.empty?

        segs = translate_to_origin(segs) if normalize_origin?(options)

        points = segs.map { |s| [[s[:x1], s[:y1]], [s[:x2], s[:y2]]] }
        polygons = LoopFinder.find_faces(points, TOLERANCE_MM)
        faces = polygons.each_with_index.map { |poly, i| build_face(i, poly, segs) }
        bounds = bounds_of(faces)

        boards, large = extract_boards(faces, bounds, options)
        containers = []
        if detect_containers?(options)
          large, containers = split_container_faces(large)
        end
        facades, openings = classify_large(large, boards)
        assemblies = detect_joints(boards, segs)

        {
          'schema' => SCHEMA_VERSION,
          'units' => 'mm',
          'input' => input_summary(all, bounds).merge('annotations' => annotations.length),
          'normalized' => {
            'vertices' => count_vertices(segs),
            'faces' => faces.length
          },
          'boards' => boards,
          'assemblies' => assemblies,
          'facades' => facades,
          'openings' => openings,
          'containers' => containers,
          'counts' => counts(segs, faces, boards, assemblies, facades, openings, containers),
          'uncertainties' => uncertainties(boards, facades, options)
        }.tap do |report|
          report['graph'] = StructuralGraph.build(report, segments: segs)
        end
      end

      # 解析 DXF 文本中的 LINE 实体（v1.0 只支持 LINE）。
      # 返回可直接传给 #analyze 的线段数组。
      def parse_dxf(text)
        pairs = []
        lines = text.to_s.split(/\r?\n/)
        i = 0
        while i + 1 < lines.length
          pairs << [lines[i].strip, lines[i + 1]]
          i += 2
        end

        segments = []
        current = nil
        pairs.each do |code, value|
          if code == '0'
            current = nil
            if value.strip == 'LINE'
              current = { handle: nil, layer: nil }
              segments << current
            end
            next
          end
          next unless current

          case code
          when '5' then current[:handle] = value.strip
          when '8' then current[:layer] = value.strip
          when '10' then current[:x1] = value.to_f
          when '20' then current[:y1] = value.to_f
          when '11' then current[:x2] = value.to_f
          when '21' then current[:y2] = value.to_f
          end
        end
        segments.select { |s| s[:x1] && s[:y1] && s[:x2] && s[:y2] }
      end

      def parse_dxf_file(path)
        parse_dxf(File.read(path, encoding: 'UTF-8', invalid: :replace, undef: :replace))
      end

      # 人类可读摘要，供控制台 / CLI 使用。
      def summary(report)
        counts = report['counts'] || {}
        lines = []
        lines << "线段 #{counts['segments']}  闭合面 #{counts['faces']}"
        lines << "板件 #{counts['boards']}（层板 #{counts['shelves']} / 顶板 #{counts['tops']} / " \
                 "侧板分段 #{counts['side_parts']} / 连续板 #{counts['continuous_panels'].to_i}）"
        lines << "拼接组件 #{counts['assemblies']}  拼接缝 #{counts['joints']}"
        lines << "正面区域 #{counts['facades']}（门扇 #{counts['doors'].to_i}）  开放空间 #{counts['openings']}" \
                 "#{counts['containers'].to_i.positive? ? "  容器面 #{counts['containers']}" : ''}"
        Array(report['boards']).each do |board|
          suffix = board['continuous'] ? "（连续板 #{Array(board['pieces']).length} 段）" : ''
          lines << format('  %-4s %-10s %8.1f × %-8.1f 厚 %-5.1f %s%s',
                          board['id'], board['kind'], board['width'], board['height'],
                          board['thickness'], "Handle #{Array(board['handles']).join('/')}", suffix)
        end
        Array(report['assemblies']).each do |assembly|
          joints = Array(assembly['joints']).map do |joint|
            "#{joint['axis']}=#{joint['position']}"
          end.join(', ')
          lines << "  拼接 #{assembly['role']}: #{Array(assembly['parts']).join(' + ')} @ #{joints}"
        end
        lines << "歧义项 #{Array(report['uncertainties']).length}"
        lines << StructuralGraph.summary(report['graph']) if report['graph']
        lines.join("\n")
      end

      private

      def empty_report(_options)
        {
          'schema' => SCHEMA_VERSION,
          'units' => 'mm',
          'input' => { 'segments' => 0, 'handles' => [], 'entity_ids' => [], 'bounds' => nil },
          'normalized' => { 'vertices' => 0, 'faces' => 0 },
          'boards' => [],
          'assemblies' => [],
          'facades' => [],
          'openings' => [],
          'containers' => [],
          'counts' => {
            'segments' => 0, 'faces' => 0, 'boards' => 0, 'shelves' => 0,
            'tops' => 0, 'side_parts' => 0, 'continuous_panels' => 0,
            'facades' => 0, 'doors' => 0, 'openings' => 0, 'containers' => 0,
            'assemblies' => 0, 'joints' => 0
          },
          'uncertainties' => [{ 'kind' => 'input', 'reason' => '没有可用线段' }],
          'graph' => StructuralGraph.build({})
        }
      end

      # ---- GeometryNormalizer -------------------------------------------

      def normalize(segments)
        Array(segments).filter_map do |item|
          seg = segment_hash(item)
          next if seg.nil?

          x1, y1, x2, y2 = seg
          next if (x1 - x2).abs <= TOLERANCE_MM && (y1 - y2).abs <= TOLERANCE_MM

          handle, layer, entity_id = item_meta(item)
          {
            handle: handle,
            layer: layer,
            entity_id: entity_id,
            x1: x1.to_f, y1: y1.to_f,
            x2: x2.to_f, y2: y2.to_f
          }
        end
      end

      def segment_hash(item)
        if item.is_a?(Hash)
          x1 = number(item, :x1, 'x1')
          y1 = number(item, :y1, 'y1')
          x2 = number(item, :x2, 'x2')
          y2 = number(item, :y2, 'y2')
          return nil if [x1, y1, x2, y2].any?(&:nil?)

          [x1, y1, x2, y2]
        elsif item.is_a?(Array) && item.length == 2
          a, b = item
          return nil unless a.is_a?(Array) && b.is_a?(Array) && a.length >= 2 && b.length >= 2

          [a[0], a[1], b[0], b[1]]
        end
      end

      # 每条线段的来源身份。`handle` 只属于 DXF；SketchUp 里用 `entity_id`
      # （Edge 的 persistent_id），两者不要混用、不要互相冒充。
      def item_meta(item)
        return [nil, nil, nil] unless item.is_a?(Hash)

        handle = item[:handle] || item['handle']
        layer = item[:layer] || item['layer']
        entity_id = item[:entity_id] || item['entity_id']
        entity_id = entity_id.to_i unless entity_id.nil?
        [handle && handle.to_s, layer && layer.to_s, entity_id]
      end

      def number(hash, symbol, string)
        value = hash[symbol]
        value = hash[string] if value.nil?
        return nil if value.nil?

        value.to_f
      end

      # 重复线段只保留一条；端点顺序无关。
      def dedupe(segments)
        seen = {}
        segments.select do |seg|
          a = [seg[:x1].round(3), seg[:y1].round(3)]
          b = [seg[:x2].round(3), seg[:y2].round(3)]
          key = [a, b].sort
          next false if seen[key]

          seen[key] = true
        end
      end

      # 默认把左下角平移到原点，输出坐标与「正立面坐标」一致；
      # 传 normalize_origin: false 可保留原始坐标。
      def normalize_origin?(options)
        value = options[:normalize_origin]
        value = options['normalize_origin'] if value.nil?
        value.nil? ? true : value
      end

      def translate_to_origin(segments)
        xs = segments.flat_map { |seg| [seg[:x1], seg[:x2]] }
        ys = segments.flat_map { |seg| [seg[:y1], seg[:y2]] }
        dx = xs.min
        dy = ys.min
        return segments if dx.abs < 1e-9 && dy.abs < 1e-9

        segments.map do |seg|
          seg.merge(x1: seg[:x1] - dx, y1: seg[:y1] - dy,
                    x2: seg[:x2] - dx, y2: seg[:y2] - dy)
        end
      end

      # ---- TopologyBuilder ----------------------------------------------

      def build_face(index, points, segments)
        points = clean_polygon(points)
        xs = points.map { |p| p[0] }
        ys = points.map { |p| p[1] }
        bbox = {
          'x0' => round(xs.min), 'x1' => round(xs.max),
          'y0' => round(ys.min), 'y1' => round(ys.max)
        }
        {
          'index' => index,
          'points' => points.map { |p| [round(p[0]), round(p[1])] },
          'bbox' => bbox,
          'width' => round(bbox['x1'] - bbox['x0']),
          'height' => round(bbox['y1'] - bbox['y0']),
          'area' => round(LoopFinder.signed_area(points).abs),
          'handles' => handles_for_face(points, segments),
          'entity_ids' => entity_ids_for_face(points, segments),
          'layers' => layers_for_face(points, segments)
        }
      end

      # 去掉连续重复点（T 型交点可能产生零长度边），避免证据误挂到别的线。
      def clean_polygon(points)
        cleaned = []
        points.each do |point|
          next if cleaned.any? && same_point?(cleaned.last, point)

          cleaned << point
        end
        cleaned.pop if cleaned.length > 1 && same_point?(cleaned.first, cleaned.last)
        cleaned
      end

      def same_point?(a, b)
        near?(a[0], b[0]) && near?(a[1], b[1])
      end

      # 这个面的每条边分别由哪些原始线段支撑，作为推理证据。
      # `key` 可以是 :handle（DXF Handle）、:entity_id（SketchUp persistent_id）
      # 或 :layer（图层名）；没有对应字段时自然为空。
      def face_evidence(points, segments, key)
        values = []
        points.each_with_index do |point, i|
          other = points[(i + 1) % points.length]
          next if same_point?(point, other)

          segments.each do |seg|
            value = seg[key]
            next if value.nil?

            values << value if segment_contains?(seg, point, other)
          end
        end
        values.compact.uniq.sort
      end

      def handles_for_face(points, segments)
        face_evidence(points, segments, :handle)
      end

      def entity_ids_for_face(points, segments)
        face_evidence(points, segments, :entity_id)
      end

      def segment_contains?(seg, p, q)
        on_segment?(seg, p) && on_segment?(seg, q)
      end

      # 这个面的边界落在哪些图层上，用来做图层语义分类。
      def layers_for_face(points, segments)
        face_evidence(points, segments, :layer)
      end

      # 图层名 → 语义角色；没有可识别图层时返回 nil，交回几何判断。
      def layer_role(layers)
        Array(layers).each do |layer|
          LAYER_ROLES.each do |role, pattern|
            return role if layer.to_s.match?(pattern)
          end
        end
        nil
      end

      # 纯标注图层：参与理解，但不参与闭合面 / 板件拓扑。
      def annotation_layer?(layer)
        %w[swing hardware frame].include?(layer_role([layer]))
      end

      def on_segment?(seg, point)
        dx = seg[:x2] - seg[:x1]
        dy = seg[:y2] - seg[:y1]
        length_sq = dx * dx + dy * dy
        return false if length_sq < 1e-9

        t = ((point[0] - seg[:x1]) * dx + (point[1] - seg[:y1]) * dy) / length_sq
        return false if t < -1e-6 || t > 1.0 + 1e-6

        px = seg[:x1] + t * dx
        py = seg[:y1] + t * dy
        Math.hypot(px - point[0], py - point[1]) <= TOLERANCE_MM
      end

      def count_vertices(segments)
        keys = {}
        segments.each do |seg|
          keys[[seg[:x1].round(3), seg[:y1].round(3)]] = true
          keys[[seg[:x2].round(3), seg[:y2].round(3)]] = true
        end
        keys.length
      end

      def bounds_of(faces)
        return nil if faces.empty?

        xs = faces.flat_map { |f| [f['bbox']['x0'], f['bbox']['x1']] }
        ys = faces.flat_map { |f| [f['bbox']['y0'], f['bbox']['y1']] }
        { 'x0' => xs.min, 'x1' => xs.max, 'y0' => ys.min, 'y1' => ys.max }
      end

      def input_summary(segments, bounds)
        {
          'segments' => segments.length,
          'handles' => segments.map { |s| s[:handle] }.compact.uniq.sort,
          'entity_ids' => segments.map { |s| s[:entity_id] }.compact.uniq.sort,
          'layers' => segments.map { |s| s[:layer] }.compact.uniq.sort,
          'bounds' => bounds
        }
      end

      # ---- BoardExtractor ----------------------------------------------

      # 窄带（长宽比大、短边小）当板件；其余大面留给正面 / 开放空间分析。
      def extract_boards(faces, bounds, options)
        boards = []
        large = []
        faces.each do |face|
          if board_face?(face) || side_face?(face, bounds)
            boards << board_from_face(face, bounds, options)
          else
            large << face
          end
        end
        boards.each_with_index { |board, i| board['id'] = "b#{i + 1}" }
        boards = merge_continuous_panels(boards) if merge_panels?(options)
        renumber_boards(boards)
        [boards, large]
      end

      # 同层横板被竖隔板切段时，工艺上仍是一块连续板（panel_assembly 语义）。
      # 只在分析层合并成一块逻辑板，几何证据保留在 pieces 里；
      # 顶板（top）不合并 —— 顶板分段通常是真实的板件拼接。
      def merge_panels?(options)
        value = options[:merge_continuous_panels]
        value = options['merge_continuous_panels'] if value.nil?
        value.nil? ? true : value
      end

      def mergeable_panel?(board)
        board['orientation'] == 'horizontal' && board['kind'] != 'top'
      end

      def merge_continuous_panels(boards)
        verticals = boards.select { |board| board['orientation'] == 'vertical' }
        mergeable = boards.select { |board| mergeable_panel?(board) }
        return boards if mergeable.length < 2

        # 先按「同一层」聚成行（y 范围相同），再在行内按 x 排序串成链。
        rows = []
        mergeable.each do |board|
          row = rows.find { |item| near?(item[:y0], board['y0']) && near?(item[:y1], board['y1']) }
          if row
            row[:boards] << board
          else
            rows << { y0: board['y0'], y1: board['y1'], boards: [board] }
          end
        end

        heads = {}
        consumed = {}
        rows.each do |row|
          chain = []
          row[:boards].sort_by { |board| board['x0'] }.each do |board|
            if chain.empty?
              chain = [board]
            elsif continuous_pieces?(chain.last, board, verticals)
              chain << board
            else
              register_chain(chain, heads, consumed)
              chain = [board]
            end
          end
          register_chain(chain, heads, consumed) unless chain.empty?
        end

        boards.each_with_object([]) do |board, out|
          next if consumed[board.object_id]

          out << (heads[board.object_id] || board)
        end
      end

      # 一条链合并成一块板，放在链首的位置；其余段标记为已消费。
      def register_chain(chain, heads, consumed)
        return if chain.length < 2

        heads[chain.first.object_id] = combine_pieces(chain)
        chain.drop(1).each { |board| consumed[board.object_id] = true }
      end

      # 两段横板算「同一块连续板」的两种情况：
      #   1. 直接相接（分割线是一条零厚度线）；
      #   2. 中间正好隔着一块竖隔板（隔板占满两段之间的空隙与板厚）。
      def continuous_pieces?(left, right, verticals)
        return true if near?(left['x1'], right['x0'])

        gap0 = left['x1']
        gap1 = right['x0']
        return false if gap1 <= gap0

        verticals.any? do |divider|
          near?(divider['x0'], gap0) && near?(divider['x1'], gap1) &&
            divider['y0'] <= left['y0'] + TOLERANCE_MM &&
            divider['y1'] >= left['y1'] - TOLERANCE_MM
        end
      end

      def combine_pieces(chain)
        return chain.first if chain.length == 1

        first = chain.first
        last = chain.last
        first.merge(
          'x1' => last['x1'],
          'width' => last['x1'] - first['x0'],
          'handles' => chain.flat_map { |board| Array(board['handles']) }.uniq.sort,
          'entity_ids' => chain.flat_map { |board| Array(board['entity_ids']) }.uniq.sort,
          'layers' => chain.flat_map { |board| Array(board['layers']) }.uniq.sort,
          'faces' => chain.map { |board| board['face'] },
          'pieces' => chain.map do |board|
            { 'face' => board['face'], 'x0' => board['x0'], 'x1' => board['x1'],
              'width' => board['width'], 'entity_ids' => board['entity_ids'] }
          end,
          'continuous' => true
        )
      end

      # 合并后重新编号，保证 id 连续且与 parts / 统计一致。
      def renumber_boards(boards)
        boards.each_with_index { |board, i| board['id'] = "b#{i + 1}" }
        boards
      end

      def board_face?(face)
        width = face['width']
        height = face['height']
        thin = [width, height].min
        long = [width, height].max
        thin.positive? && thin <= STRIP_MAX_MM &&
          long >= MIN_STRIP_LENGTH_MM && long >= thin * ASPECT_MIN
      end

      # 变宽度侧板：正立面里侧板可能加宽到 150mm 左右（端部见光 / 收口），
      # 超过 STRIP_MAX_MM 但仍是同一块侧板。只认「贴外框单侧边 + 足够高 +
      # 宽度不超过总宽 15%」的竖面；整面大板同时贴两条边，不会被误判。
      def side_face?(face, bounds)
        return false unless bounds
        # 图层已说明是门板 / 背板时，即使又窄又高也不当侧板。
        return false if %w[door back].include?(layer_role(face['layers']))

        width = face['width']
        height = face['height']
        return false unless height > width && height >= MIN_STRIP_LENGTH_MM
        return false if width > (bounds['x1'] - bounds['x0']) * SIDE_MAX_RATIO

        touches_left = near?(face['bbox']['x0'], bounds['x0'])
        touches_right = near?(face['bbox']['x1'], bounds['x1'])
        touches_left ^ touches_right
      end

      def board_from_face(face, bounds, options)
        width = face['width']
        height = face['height']
        horizontal = width >= height
        thin = [width, height].min
        {
          'id' => nil,
          'kind' => board_kind(face, bounds, horizontal, thin),
          'orientation' => horizontal ? 'horizontal' : 'vertical',
          'x0' => face['bbox']['x0'], 'x1' => face['bbox']['x1'],
          'y0' => face['bbox']['y0'], 'y1' => face['bbox']['y1'],
          'width' => width, 'height' => height,
          'thickness' => thin,
          'depth' => depth_option(options),
          'layer_role' => layer_role(face['layers']),
          'handles' => face['handles'],
          'entity_ids' => face['entity_ids'],
          'layers' => face['layers'],
          'continuous' => false,
          'face' => face['index']
        }
      end

      def board_kind(face, bounds, horizontal, thin)
        if horizontal
          if thin <= SHELF_MAX_MM
            'shelf'
          elsif bounds && near?(face['bbox']['y1'], bounds['y1'])
            'top'
          else
            'rail'
          end
        elsif bounds && near?(face['bbox']['x0'], bounds['x0'])
          'left_side'
        elsif bounds && near?(face['bbox']['x1'], bounds['x1'])
          'right_side'
        else
          'divider'
        end
      end

      # ---- FacadeAnalyzer / OpeningAnalyzer ----------------------------

      # 容器面：没有被内部分割线打断的「外框套内框」环面。
      # 它包含另一个正面 / 开放区域，本身既不是板件，也不该和内部区域重复计面积。
      # 只把包含另一个**大面**的外框标成容器；只包含一块浮板的大面仍按正面区域处理
      # （可能是一块背后板 / 门扇，浮板是前面的层板）。
      def split_container_faces(large)
        # 按面积从大到小：容器一定比它包含的面大，所以只需向更小的面查找，
        # 遇到面积相等即可停止。普通网格 / 并排区域因此接近 O(n)。
        sorted = large.sort_by { |face| -face['area'].to_f }
        container_ids = {}
        sorted.each_with_index do |face, index|
          (index + 1).upto(sorted.length - 1) do |j|
            other = sorted[j]
            break if other['area'].to_f >= face['area'].to_f

            if strictly_contains?(face['bbox'], other['bbox'])
              container_ids[face.object_id] = true
              break
            end
          end
        end
        containers = []
        rest = []
        large.each do |face|
          if container_ids[face.object_id]
            containers << region_entry(face, 'container').merge('role' => 'container')
          else
            rest << face
          end
        end
        [rest, containers]
      end

      def strictly_contains?(outer, inner)
        outer['x0'] < inner['x0'] - TOLERANCE_MM &&
          outer['x1'] > inner['x1'] + TOLERANCE_MM &&
          outer['y0'] < inner['y0'] - TOLERANCE_MM &&
          outer['y1'] > inner['y1'] + TOLERANCE_MM
      end

      def detect_containers?(options)
        value = options[:detect_containers]
        value = options['detect_containers'] if value.nil?
        value.nil? ? true : value
      end

      # 大面分三类：图层直接标明门板的是门扇；位于层板堆叠范围内的是开放空间；
      # 其余是正面区域。没有图层时，正面区域到底是门扇还是封板仍需门板规则确认。
      def classify_large(large, boards)
        shelves = boards.select { |board| board['kind'] == 'shelf' }
        lowest_shelf = shelves.map { |board| board['y0'] }.min
        facades = []
        openings = []
        large.each do |face|
          role = layer_role(face['layers'])
          if %w[door swing].include?(role)
            facades << region_entry(face, 'facade').merge('role' => 'door', 'certain' => true)
            next
          end
          # 背板 / 五金 / 范围框不是正立面构件，不参与正面 / 开放空间分类。
          next if %w[back hardware frame].include?(role)

          if open_space?(face, shelves, lowest_shelf)
            openings << region_entry(face, 'open')
          else
            facades << region_entry(face, 'facade').merge('role' => 'facade', 'certain' => false)
          end
        end
        [facades, openings]
      end

      def open_space?(face, shelves, lowest_shelf)
        return false if shelves.empty? || lowest_shelf.nil?

        bbox = face['bbox']
        shares_shelf = shelves.any? do |shelf|
          (near?(bbox['y0'], shelf['y1']) || near?(bbox['y1'], shelf['y0'])) &&
            overlap?(bbox['x0'], bbox['x1'], shelf['x0'], shelf['x1'])
        end
        # 最低层板之下的区域是柜门 / 封板，不算开放格。
        shares_shelf && bbox['y1'] > lowest_shelf + TOLERANCE_MM
      end

      def region_entry(face, type)
        {
          'type' => type,
          'x0' => face['bbox']['x0'], 'x1' => face['bbox']['x1'],
          'y0' => face['bbox']['y0'], 'y1' => face['bbox']['y1'],
          'width' => face['width'], 'height' => face['height'],
          'area' => face['area'],
          'handles' => face['handles'],
          'entity_ids' => face['entity_ids'],
          'face' => face['index']
        }
      end

      # ---- JointDetector ------------------------------------------------

      # 同一条线上相邻的两块板 = 拼接关系，而不是一块长板。
      # 竖板按 x 范围分组、横板按 y 范围分组，只把真正相邻（端点相接）的连起来。
      def detect_joints(boards, segments)
        assemblies = []
        assemblies.concat(vertical_assemblies(boards, segments))
        assemblies.concat(horizontal_assemblies(boards, segments))
        assemblies
      end

      def vertical_assemblies(boards, segments)
        vertical = boards.select { |board| board['orientation'] == 'vertical' }
        side_boards, other_boards = vertical.partition do |board|
          %w[left_side right_side].include?(board['kind'])
        end
        # 侧板按左右分组，而不是按精确 x 范围：侧板加宽后上下两段的 x 范围
        # 可能不同（如 50mm + 150mm），但仍是同一侧的拼接。
        groups = side_boards.group_by { |board| board['kind'] }
        groups = groups.merge(other_boards.group_by do |board|
          [round(board['x0']), round(board['x1'])]
        end)
        groups.filter_map do |_range, parts|
          next if parts.length < 2

          sorted = parts.sort_by { |board| board['y0'] }
          joints = sorted.each_cons(2).filter_map do |lower, upper|
            next unless near?(lower['y1'], upper['y0'])

            {
              'type' => 'edge_to_edge',
              'axis' => 'y',
              'position' => round(lower['y1']),
              'x0' => round(lower['x0']), 'x1' => round(lower['x1']),
              'parts' => [lower['id'], upper['id']],
              'handles' => seam_handles(segments, lower['x0'], lower['x1'], lower['y1'], 'horizontal'),
              'entity_ids' => seam_entity_ids(segments, lower['x0'], lower['x1'], lower['y1'], 'horizontal')
            }
          end
          next if joints.empty?

          assembly_entry(sorted, joints, 'vertical')
        end
      end

      def horizontal_assemblies(boards, segments)
        horizontal = boards.select { |board| board['orientation'] == 'horizontal' }
        horizontal.group_by { |board| [round(board['y0']), round(board['y1'])] }
                  .filter_map do |_range, parts|
          next if parts.length < 2

          sorted = parts.sort_by { |board| board['x0'] }
          joints = sorted.each_cons(2).filter_map do |left, right|
            next unless near?(left['x1'], right['x0'])

            {
              'type' => 'edge_to_edge',
              'axis' => 'x',
              'position' => round(left['x1']),
              'y0' => round(left['y0']), 'y1' => round(left['y1']),
              'parts' => [left['id'], right['id']],
              'handles' => seam_handles(segments, left['y0'], left['y1'], left['x1'], 'vertical'),
              'entity_ids' => seam_entity_ids(segments, left['y0'], left['y1'], left['x1'], 'vertical')
            }
          end
          next if joints.empty?

          assembly_entry(sorted, joints, 'horizontal')
        end
      end

      def assembly_entry(parts, joints, orientation)
        first = parts.first
        role = if orientation == 'vertical'
                 case first['kind']
                 when 'right_side' then 'right_side_panel'
                 when 'left_side' then 'left_side_panel'
                 else 'side_assembly'
                 end
               elsif first['kind'] == 'top'
                 'top_panel'
               else
                 'panel_assembly'
               end
        {
          'role' => role,
          'orientation' => orientation,
          'parts' => parts.map { |board| board['id'] },
          'entity_ids' => parts.flat_map { |board| Array(board['entity_ids']) }.uniq.sort,
          'joints' => joints
        }
      end

      # 拼接缝由哪条原始线段支撑（同一条线可能同时是面板分割线）。
      def seam_evidence(segments, a0, a1, position, axis, key)
        segments.select do |seg|
          if axis == 'horizontal'
            near?(seg[:y1], position) && near?(seg[:y2], position) &&
              [seg[:x1], seg[:x2]].min <= a0 + TOLERANCE_MM &&
              [seg[:x1], seg[:x2]].max >= a1 - TOLERANCE_MM
          else
            near?(seg[:x1], position) && near?(seg[:x2], position) &&
              [seg[:y1], seg[:y2]].min <= a0 + TOLERANCE_MM &&
              [seg[:y1], seg[:y2]].max >= a1 - TOLERANCE_MM
          end
        end.map { |seg| seg[key] }.compact.uniq.sort
      end

      def seam_handles(segments, a0, a1, position, axis)
        seam_evidence(segments, a0, a1, position, axis, :handle)
      end

      def seam_entity_ids(segments, a0, a1, position, axis)
        seam_evidence(segments, a0, a1, position, axis, :entity_id)
      end

      # ---- StructuralInference / ParameterResolver ---------------------

      def counts(segments, faces, boards, assemblies, facades, openings, containers = [])
        {
          'segments' => segments.length,
          'faces' => faces.length,
          'boards' => boards.length,
          'shelves' => boards.count { |board| board['kind'] == 'shelf' },
          'tops' => boards.count { |board| board['kind'] == 'top' },
          'side_parts' => boards.count { |board| %w[left_side right_side].include?(board['kind']) },
          'continuous_panels' => boards.count { |board| board['continuous'] },
          'facades' => facades.length,
          'doors' => facades.count { |facade| facade['role'] == 'door' },
          'openings' => openings.length,
          'containers' => containers.length,
          'assemblies' => assemblies.length,
          'joints' => assemblies.sum { |assembly| Array(assembly['joints']).length }
        }
      end

      def uncertainties(boards, facades, options)
        items = []
        facades.each do |facade|
          next if facade['certain']

          items << {
            'kind' => 'facade',
            'face' => facade['face'],
            'reason' => '正面区域：是门扇还是封板，需要门板材质/规则确认'
          }
        end
        boards.each do |board|
          next unless %w[rail divider].include?(board['kind'])

          items << {
            'kind' => 'board_role',
            'board' => board['id'],
            'reason' => "窄板 #{board['kind']} 的语义（横撑/竖隔板）需要更多图纸信息"
          }
        end
        if depth_option(options).nil?
          items << {
            'kind' => 'parameter',
            'reason' => '未提供柜体深度，ParameterResolver 暂不填 depth'
          }
        end
        items
      end

      def depth_option(options)
        value = options[:depth_mm]
        value = options['depth_mm'] if value.nil?
        value.nil? ? nil : value.to_f
      end

      # ---- helpers ------------------------------------------------------

      def near?(a, b)
        (a.to_f - b.to_f).abs <= TOLERANCE_MM
      end

      def overlap?(a0, a1, b0, b1)
        [a0, b0].max <= [a1, b1].min + TOLERANCE_MM
      end

      def round(value)
        value.to_f.round(3)
      end
    end
  end
end
