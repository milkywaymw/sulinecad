# frozen_string_literal: true

module Sulinecad
  # 从 CAD 粘贴进来的平面边线中提取最小闭合面（柜体单元格）。
  # 关键：CAD 线条在 T 型交点处并未打断，必须先在交点处切分边，
  #       再用半边结构遍历所有面，而不是简单找闭合环。
  #
  # 性能：顶点合并、T 型交点查找、线段求交都用均匀网格索引，
  #       避免 O(V²) / O(S²)。密集整图（数千条线）也能在秒级完成。
  module LoopFinder
    DEFAULT_TOLERANCE_IN = 0.001 # 0.0254 mm

    # 递归收集边线，并把局部坐标变换到模型世界坐标。
    # 返回 [[x1, y1], [x2, y2]] 形式的 XY 线段数组。
    # 传入 layers 时，同步收集每条边所在的图层名（与 out 一一对应）。
    # 传入 ids 时，同步收集每条边的 `persistent_id`（模型内稳定身份，不是 DXF Handle）。
    def self.collect_edges(entities, transform = nil, out = [], layers = nil, ids = nil)
      identity = transform || Geom::Transformation.new
      entities.each do |entity|
        case entity
        when Sketchup::Edge
          p1 = identity * entity.start.position
          p2 = identity * entity.end.position
          out << [[p1.x, p1.y], [p2.x, p2.y]]
          layers << entity.layer.name if layers
          ids << entity.persistent_id if ids
        when Sketchup::ComponentInstance
          collect_edges(entity.definition.entities, identity * entity.transformation, out, layers, ids)
        when Sketchup::Group
          collect_edges(entity.entities, identity * entity.transformation, out, layers, ids)
        end
      end
      out
    end

    # 输入线段数组，输出逆时针有向面（每个面为 XY 点数组）。
    def self.find_faces(segments, tol = DEFAULT_TOLERANCE_IN)
      tol = tol.to_f
      tol = DEFAULT_TOLERANCE_IN if tol <= 0
      raw = []
      segments.each do |p1, p2|
        next unless p1.is_a?(Array) && p2.is_a?(Array)
        next if p1.length < 2 || p2.length < 2

        raw << [p1, p2]
      end
      return [] if raw.empty?

      cell = grid_cell_size(raw, tol)
      vertex_grid = { cell: cell, cells: {} }
      vertices = []
      base_segments = []
      raw.each do |p1, p2|
        a = vertex_index(vertices, p1, tol, vertex_grid)
        b = vertex_index(vertices, p2, tol, vertex_grid)
        base_segments << [a, b] unless a == b
      end
      return [] if vertices.empty? || base_segments.empty?

      points_on = base_segments.map { [0.0, 1.0] }

      # 每条边上所有落在它上面的已有顶点（T 型交点）
      base_segments.each_with_index do |(a, b), i|
        candidates = vertices_in_bbox(vertices, vertex_grid, vertices[a], vertices[b], tol)
        candidates.each do |vi|
          next if vi == a || vi == b

          t = parameter_on(base_segments, vertices, i, vertices[vi], tol)
          points_on[i] << t if t
        end
      end

      # 两条边之间的真正交叉点：只比较落在同一网格单元里的线段对。
      seg_grid = build_segment_grid(base_segments, vertices, cell)
      seen_pairs = {}
      count = base_segments.length
      seg_grid.each_value do |indices|
        indices.each_with_index do |i, position|
          ((position + 1)...indices.length).each do |k|
            j = indices[k]
            # 平行线不会相交；共线重叠由上面的 T 型交点处理。
            next if parallel_segments?(base_segments, vertices, i, j)

            key = i < j ? i * count + j : j * count + i
            next if seen_pairs[key]

            seen_pairs[key] = true
            crossing = intersection(base_segments[i], base_segments[j], vertices, tol)
            next unless crossing

            ti = parameter_on(base_segments, vertices, i, crossing, tol)
            tj = parameter_on(base_segments, vertices, j, crossing, tol)
            points_on[i] << ti if ti
            points_on[j] << tj if tj
          end
        end
      end

      # 切分成原子线段
      atomic = []
      base_segments.each_with_index do |(a, b), i|
        ts = points_on[i].select { |t| t >= -tol && t <= 1.0 + tol }
                         .map { |t| [[t, 0.0].max, 1.0].min }.uniq.sort
        next if ts.length < 2

        indices = ts.map do |t|
          point = [
            vertices[a][0] + t * (vertices[b][0] - vertices[a][0]),
            vertices[a][1] + t * (vertices[b][1] - vertices[a][1])
          ]
          vertex_index(vertices, point, tol, vertex_grid)
        end
        # 相邻 t 可能因容差合并映射到同一个顶点；若不去重，会生成零长度
        # 原子边。零长度边没有方向，会破坏半边结构的「反向边」查找，
        # 导致整块面丢失（Ruby 3.2.2 下尤其明显）。
        indices.uniq!
        indices.each_cons(2) do |u, v|
          atomic << (u < v ? [u, v] : [v, u])
        end
      end
      atomic.uniq!
      return [] if atomic.empty?

      build_faces(vertices, atomic)
    end

    def self.signed_area(polygon)
      sum = 0.0
      polygon.each_with_index do |p, i|
        q = polygon[(i + 1) % polygon.length]
        sum += p[0] * q[1] - q[0] * p[1]
      end
      sum / 2.0
    end

    # ---- 网格索引 --------------------------------------------------------

    # 网格边长：按整体跨度 / √线段数 估计，至少 4 倍容差，
    # 保证「容差内合并」只需检查相邻 3×3 个格子。
    def self.grid_cell_size(raw, tol)
      xs = []
      ys = []
      raw.each do |p1, p2|
        xs << p1[0].to_f << p2[0].to_f
        ys << p1[1].to_f << p2[1].to_f
      end
      span = [xs.max - xs.min, ys.max - ys.min].max
      count = [raw.length, 1].max
      [span / Math.sqrt(count), tol * 4.0].max
    end

    def self.cell_of(point, cell)
      [(point[0].to_f / cell).floor, (point[1].to_f / cell).floor]
    end

    # 把顶点放进网格；查询时只看 3×3 邻域，平均 O(1)。
    def self.vertex_index(vertices, point, tol, grid = nil)
      if grid
        cell = grid[:cell]
        cx, cy = cell_of(point, cell)
        (-1..1).each do |dx|
          (-1..1).each do |dy|
            list = grid[:cells][[cx + dx, cy + dy]]
            next unless list

            list.each do |index|
              existing = vertices[index]
              return index if (existing[0] - point[0]).abs <= tol &&
                              (existing[1] - point[1]).abs <= tol
            end
          end
        end
        vertices << [point[0].to_f, point[1].to_f]
        index = vertices.length - 1
        (grid[:cells][[cx, cy]] ||= []) << index
        return index
      end

      # 无网格时的线性实现（兼容旧调用）。
      vertices.each_with_index do |existing, index|
        dx = (existing[0] - point[0]).abs
        dy = (existing[1] - point[1]).abs
        return index if dx <= tol && dy <= tol
      end
      vertices << [point[0].to_f, point[1].to_f]
      vertices.length - 1
    end

    # 线段包围盒覆盖的顶点。t 落在 [0,1] 之外的顶点最终会被夹到端点，
    # 不会产生新的原子线段，所以只需要查包围盒外扩一个容差。
    def self.vertices_in_bbox(vertices, grid, a, b, tol)
      cell = grid[:cell]
      min_x = [a[0], b[0]].min - tol
      max_x = [a[0], b[0]].max + tol
      min_y = [a[1], b[1]].min - tol
      max_y = [a[1], b[1]].max + tol
      cx0 = (min_x / cell).floor
      cx1 = (max_x / cell).floor
      cy0 = (min_y / cell).floor
      cy1 = (max_y / cell).floor
      result = []
      seen = {}
      (cx0..cx1).each do |cx|
        (cy0..cy1).each do |cy|
          list = grid[:cells][[cx, cy]]
          next unless list

          list.each do |index|
            next if seen[index]

            seen[index] = true
            result << index
          end
        end
      end
      result
    end

    # 每条线段登记到它包围盒覆盖的所有网格单元。
    def self.build_segment_grid(base_segments, vertices, cell)
      grid = {}
      base_segments.each_with_index do |(a, b), index|
        x0, x1 = [vertices[a][0], vertices[b][0]].minmax
        y0, y1 = [vertices[a][1], vertices[b][1]].minmax
        cx0 = (x0 / cell).floor
        cx1 = (x1 / cell).floor
        cy0 = (y0 / cell).floor
        cy1 = (y1 / cell).floor
        (cx0..cx1).each do |cx|
          (cy0..cy1).each do |cy|
            (grid[[cx, cy]] ||= []) << index
          end
        end
      end
      grid
    end

    def self.parallel_segments?(base_segments, vertices, i, j)
      a = vertices[base_segments[i][0]]
      b = vertices[base_segments[i][1]]
      c = vertices[base_segments[j][0]]
      d = vertices[base_segments[j][1]]
      (b[0] - a[0]) * (d[1] - c[1]) - (b[1] - a[1]) * (d[0] - c[0]) < 1e-12 &&
        (b[0] - a[0]) * (d[1] - c[1]) - (b[1] - a[1]) * (d[0] - c[0]) > -1e-12
    end

    # ---- private helpers -------------------------------------------------

    def self.parameter_on(segments, vertices, index, point, tol)
      a = vertices[segments[index][0]]
      b = vertices[segments[index][1]]
      dx = b[0] - a[0]
      dy = b[1] - a[1]
      length_sq = dx * dx + dy * dy
      return nil if length_sq < 1e-12

      t = ((point[0] - a[0]) * dx + (point[1] - a[1]) * dy) / length_sq
      return nil if t < -tol || t > 1.0 + tol

      projected_x = a[0] + t * dx
      projected_y = a[1] + t * dy
      distance = Math.sqrt((point[0] - projected_x)**2 + (point[1] - projected_y)**2)
      distance <= tol ? t : nil
    end

    def self.intersection(seg_a, seg_b, vertices, tol)
      a = vertices[seg_a[0]]
      b = vertices[seg_a[1]]
      c = vertices[seg_b[0]]
      d = vertices[seg_b[1]]
      rx = b[0] - a[0]
      ry = b[1] - a[1]
      sx = d[0] - c[0]
      sy = d[1] - c[1]
      denominator = rx * sy - ry * sx
      return nil if denominator.abs < 1e-12

      qx = c[0] - a[0]
      qy = c[1] - a[1]
      t = (qx * sy - qy * sx) / denominator
      u = (qx * ry - qy * rx) / denominator
      return nil if t < -tol || t > 1.0 + tol || u < -tol || u > 1.0 + tol

      [a[0] + t * rx, a[1] + t * ry]
    end

    def self.build_faces(vertices, atomic)
      count = atomic.length
      source = Array.new(count * 2)
      target = Array.new(count * 2)
      angle = Array.new(count * 2)
      atomic.each_with_index do |(u, v), i|
        source[2 * i] = u
        target[2 * i] = v
        source[2 * i + 1] = v
        target[2 * i + 1] = u
      end
      (0...(count * 2)).each do |half|
        dx = vertices[target[half]][0] - vertices[source[half]][0]
        dy = vertices[target[half]][1] - vertices[source[half]][1]
        angle[half] = Math.atan2(dy, dx)
      end

      outgoing = Array.new(vertices.length) { [] }
      (0...(count * 2)).each { |half| outgoing[source[half]] << half }
      outgoing.each { |list| list.sort_by! { |half| angle[half] } }

      # 沿半边前进时保持面在左侧：到达顶点后取「反向边」的顺时针前驱。
      successor = Array.new(count * 2)
      (0...(count * 2)).each do |half|
        list = outgoing[target[half]]
        reverse = list.find { |other| target[other] == source[half] }
        next unless reverse

        position = list.index(reverse)
        successor[half] = list[(position - 1) % list.length]
      end

      visited = Array.new(count * 2, false)
      faces = []
      (0...(count * 2)).each do |start|
        next if visited[start]

        polygon = []
        half = start
        loop do
          break if visited[half] || half.nil?

          visited[half] = true
          polygon << vertices[source[half]]
          half = successor[half]
          break if half == start || half.nil?
        end
        next if polygon.length < 3
        next unless signed_area(polygon) > 1e-9

        faces << polygon
      end
      faces
    end
  end
end
