# frozen_string_literal: true

require 'time'
require_relative 'threshold_learner'
require_relative 'generation_trace'
require_relative 'rule_engine'
require_relative 'graph_generation'

module Sulinecad
  # 按用户人工纠正的理想对象构造柜体，按线框特征自动切换三种样式：
  #   - 无内侧边线（如 2400×250）→ 组件#2：侧板/底板缩进在前层薄板与背板之间。
  #   - 有内侧边线且为板厚宽（如 1600×2400）→ 组件#3：侧板前伸到 Y=0，
  #     底板在最下方横线处，补中间横板。
  #   - 有内侧边线且宽度不等（如 2000×2400，左 50/右 18）→ 组件#4：
  #     侧板按 CAD 实际距离取宽，底板在最下方横线处（无则 Z=0），补中间横板，
  #     只保留顶部为外框横线或横板上沿的开间薄板。
  #   - 侧边线被贯穿横线切成多段（如 1600×2800，Y=2100 贯穿）→ 组件#5：
  #     侧板按段生成、Z 上限截到顶横板下沿，顶横板通宽，不生成中间横板。
  # X 为宽度，CAD 局部 Y 映射为世界 Z（高度自动识别为线框 Y 跨度），
  # 深度取设置值（350mm），离地固定 317.5mm。
  module CabinetBuilder
    MM_PER_INCH = 25.4
    BASE_HEIGHT_MM = 317.5
    MATERIAL_COLORS = { '浅灰' => [221, 217, 213], 'default' => [163, 143, 119] }.freeze

    # origin 为源 DWG 组件的世界插入点 [x, y, z]，柜体相对它摆放。
    # segments 为原始线框线段，用于识别面数据会合并掉的局部双横线。
    def self.build(faces, settings, origin = [0.0, 0.0, 0.0], segments = nil)
      return nil if faces.empty?

      Sulinecad::GenerationTrace.start(
        'method' => 'rules',
        'depth_mm' => settings['depth_mm'].to_f,
        'board_thickness_mm' => settings['board_thickness_mm'].to_f
      )

      thickness_in = settings['board_thickness_mm'].to_f / MM_PER_INCH
      depth_in = settings['depth_mm'].to_f / MM_PER_INCH
      tol = thickness_in * 0.5

      all_points = faces.flatten(1)
      outer_x0 = all_points.map { |p| p[0] }.min
      outer_x1 = all_points.map { |p| p[0] }.max
      outer_y0 = all_points.map { |p| p[1] }.min
      outer_y1 = all_points.map { |p| p[1] }.max
      outer_width = outer_x1 - outer_x0
      outer_height = outer_y1 - outer_y0
      return nil if outer_width <= thickness_in * 2 || outer_height <= thickness_in * 2

      # 「从 CAD 粘贴」会把线框几何居中到定义原点，外框左下角可能是负值。
      # 构建器内部按外框左下角 = (0,0) 生成板件，这里把输入坐标归一化到 (0,0)，
      # 并记下原始偏移，实例定位时一次性补偿，避免板件与实例各偏移一次。
      shift_x = outer_x0
      shift_y = outer_y0
      if shift_x != 0.0 || shift_y != 0.0
        faces = faces.map { |face| face.map { |p| [p[0] - shift_x, p[1] - shift_y] } }
        segments = segments.map do |a, b|
          [[a[0] - shift_x, a[1] - shift_y], [b[0] - shift_x, b[1] - shift_y]]
        end if segments
        outer_x0 = 0.0
        outer_y0 = 0.0
        outer_x1 = outer_width
        outer_y1 = outer_height
        DebugLog.log("cabinet normalize: shift=#{(shift_x * MM_PER_INCH).round(1)}mm," \
                     "#{(shift_y * MM_PER_INCH).round(1)}mm size=" \
                     "#{(outer_width * MM_PER_INCH).round(1)}x" \
                     "#{(outer_height * MM_PER_INCH).round(1)}mm")
      end

      # M3-1：开关打开时，先把线框交给结构分析，取得拼接缝位置 / 顶板分段。
      # 默认关闭；分析失败或图纸过大时返回 nil，生成端完全走原逻辑。
      graph = use_structural_graph?(settings) ? graph_directives_for(segments, settings) : nil
      # M3-2：承托板单独开关。目前只让「壁龛顶面」读结构图边界，其余承托板
      # 仅把空间证据写进 trace；不改变 M3-1 的侧板 / 顶板接管。
      support_graph = graph && structural_support_boards?(settings) ? graph : nil

      # 左右边线面：贴外框、窄竖条；宽度直接取 CAD 实际距离。
      # 贯穿横线可能把侧边线切成多段（如水框 Y=2100），此时侧板也按段生成。
      left_strips = faces.select do |face|
        min_x(face) <= outer_x0 + tol &&
          span_x(face) <= outer_width * 0.15 && span_y(face) > thickness_in
      end.sort_by { |face| min_y(face) }
      right_strips = faces.select do |face|
        max_x(face) >= outer_x1 - tol &&
          span_x(face) <= outer_width * 0.15 && span_y(face) > thickness_in
      end.sort_by { |face| min_y(face) }
      has_side_strips = !left_strips.empty? || !right_strips.empty?
      split_sides = left_strips.length > 1 || right_strips.length > 1
      left_width = left_strips.empty? ? thickness_in : span_x(left_strips.first)
      right_width = right_strips.empty? ? thickness_in : span_x(right_strips.first)
      left_edge = outer_x0 + left_width
      right_edge = outer_x1 - right_width
      # 顶横条常画在两侧板内边之间而非通宽外框，按内宽（约 80% 外宽）识别即可，
      # 不能要求 90% 通宽，否则顶横板与开间薄板都不会生成。
      top_strip = faces.select do |face|
        span_x(face) >= outer_width * Sulinecad::ThresholdLearner.get('wide_ratio') && max_y(face) >= outer_y1 - tol
      end.max_by { |face| min_y(face) }
      top_bottom = top_strip ? min_y(top_strip) : outer_y1

      # 顶板沿 X 拼成几段时，任何单段都可能不到通宽阈值，原来的「整块顶板」
      # 识别会漏掉，顶带会被当成开间生成格子薄板。图里给了每段真实范围，
      # 这里按段生成结构板，并让分段线成为顶带下沿。
      graph_top_parts = nil
      if graph && Array(graph['top_parts']).length >= 2
        graph_top_parts = Array(graph['top_parts']).map do |part|
          {
            x0: part['x0'].to_f / MM_PER_INCH, x1: part['x1'].to_f / MM_PER_INCH,
            y0: part['y0'].to_f / MM_PER_INCH, y1: part['y1'].to_f / MM_PER_INCH
          }
        end
        top_bottom = graph_top_parts.map { |part| part[:y0] }.min
      end

      # 面数据会把局部双横线合并进大面，横板只能从原始线段识别。
      horizontal_lines = []
      if segments
        segments.each do |p1, p2|
          next unless (p1[1] - p2[1]).abs <= tol
          x0, x1 = [p1[0], p2[0]].minmax
          next if x1 - x0 <= thickness_in
          next unless p1[1] > outer_y0 + tol && p1[1] < outer_y1 - tol
          horizontal_lines << { x0: x0, x1: x1, y: (p1[1] + p2[1]) / 2.0 }
        end
      end
      horizontal_lines.sort_by! { |line| line[:y] }

      # 通宽横线用于给“缺侧边线的一侧”分段；局部双横线（间距约板厚、非通宽）生成横板，
      # 并让它覆盖的开间不再生成竖向格子薄板。
      full_width_splits = horizontal_lines.select do |line|
        line[:x1] - line[:x0] >= outer_width * Sulinecad::ThresholdLearner.get('wide_ratio') && line[:y] < top_bottom - tol
      end.map { |line| line[:y] }.uniq

      local_strips = []
      line_groups = horizontal_lines.group_by { |line| (line[:y] / (tol * 0.5)).round }
                                    .map do |_key, lines|
        { y: lines.sum { |line| line[:y] } / lines.length, lines: lines }
      end.sort_by { |group| group[:y] }
      line_groups.each_cons(2) do |lower, upper|
        next unless (upper[:y] - lower[:y] - thickness_in).abs <= tol
        lower[:lines].each do |a|
          upper[:lines].each do |b|
            # 有一侧是通宽横线时，该处已由通宽中间横板处理，不再算局部横板。
            next if a[:x1] - a[:x0] >= outer_width * Sulinecad::ThresholdLearner.get('full_ratio') || b[:x1] - b[:x0] >= outer_width * Sulinecad::ThresholdLearner.get('full_ratio')
            x0 = [a[:x0], b[:x0]].max
            x1 = [a[:x1], b[:x1]].min
            next unless x1 - x0 > thickness_in && x1 - x0 < outer_width * Sulinecad::ThresholdLearner.get('full_ratio')
            local_strips << { x0: x0, x1: x1, y0: lower[:y], y1: upper[:y] }
          end
        end
      end
      # 侧板高度直接取侧边线的 Y 跨度：侧边线止于顶横板下沿（如 832）就到 832，
      # 延伸到顶横板区域（如通高 2400）就通高。完全由线框识别，不写死柜高。
      # 同层横板被竖隔板切成两段时，按工艺口径合并成一块连续板（见方法注释）。
      local_strips = merge_continuous_strips(local_strips, thickness_in, tol) if merge_shelves?(settings)
      side_strips = left_strips + right_strips
      side_top = side_strips.empty? ? top_bottom : side_strips.map { |face| max_y(face) }.max
      # 左右分别判断：哪一侧的侧边线画到柜顶，该侧侧板就通高，顶横板/前饰条
      # 在这一侧收进侧板内边；侧边线止于顶横板下沿的一侧，侧板止于顶横板下沿，
      # 顶横板通到外框。CAD 常只把见光侧画通高，另一侧压在顶板下
      # （2026-12-02 四门衣柜纠正：顶横线画在两侧板内边之间）。
      left_covers_top = left_strips.any? { |face| max_y(face) >= outer_y1 - tol }
      right_covers_top = right_strips.any? { |face| max_y(face) >= outer_y1 - tol }
      inset_left = has_side_strips && left_covers_top
      inset_right = has_side_strips && right_covers_top
      top_x0 = inset_left ? left_edge : outer_x0
      top_x1 = inset_right ? right_edge : outer_x1

      # 横线细条可能被 T 型交点切成多块，按 Y 范围分组后合并判断宽度。
      thin_faces = faces.select do |face|
        span_y(face) <= thickness_in + tol &&
          min_y(face) > outer_y0 + tol && max_y(face) <= outer_y1 + tol &&
          !face.equal?(top_strip)
      end
      horizontal_strips = thin_faces.group_by do |face|
        [(min_y(face) / tol).round, (max_y(face) / tol).round]
      end.map do |_key, group|
        {
          y0: group.map { |face| min_y(face) }.min,
          y1: group.map { |face| max_y(face) }.max,
          x0: group.map { |face| min_x(face) }.min,
          x1: group.map { |face| max_x(face) }.max
        }
      end.select { |strip| strip[:x1] - strip[:x0] >= outer_width * Sulinecad::ThresholdLearner.get('full_ratio') }
          .sort_by { |strip| strip[:y0] }

      bays = faces.select do |face|
        span_x(face) > thickness_in * 2 && span_y(face) > thickness_in * 2 &&
          !left_strips.include?(face) && !right_strips.include?(face) &&
          span_x(face) < outer_width * Sulinecad::ThresholdLearner.get('full_ratio')
      end.sort_by { |face| [min_y(face), min_x(face)] }

      # 顶带已按拼接段生成结构板，不能再当开间补格子薄板。
      bays = bays.reject { |face| min_y(face) >= top_bottom - tol } if graph_top_parts

      # 无内部竖向分隔的单开间：内部横线即为底板位置，前侧补见光板。
      has_internal_dividers = bays.length > 1 ||
        faces.any? do |face|
          min_x(face) > left_edge + tol && max_x(face) < right_edge - tol &&
            span_y(face) > thickness_in
        end
      bottom_line = if has_internal_dividers
        nil
      else
        horizontal_lines.select do |line|
          line[:y] > outer_y0 + tol && line[:y] < top_bottom - tol
        end.map { |line| line[:y] }.min
      end

      # 单开间里用重复线段围出的闭合矩形 = 抽屉/门板（CAD 画门的常见画法）。
      # 例如床头柜下格左右内边线各重复一段、底边重复，围成 18..432 × 0..182。
      # 这是启发式规则，可用设置 door_from_duplicate_lines 关闭。
      door_rule_enabled = settings['door_from_duplicate_lines']
      door_rule_enabled = true if door_rule_enabled.nil?
      door_rects = if segments && !has_internal_dividers && door_rule_enabled
        detect_door_rects(segments, thickness_in, tol, outer_width, outer_height)
      else
        []
      end
      # 门从柜底开始 → 这一格是封闭仓，底板落柜底，不跟着内部横线抬高。
      bottom_is_door_bay = door_rects.any? { |rect| rect[:z0] <= outer_y0 + tol }

      original_bays = bays.dup

      # 局部横板覆盖的开间不再生成竖向薄板。
      bays = bays.reject do |face|
        x0 = min_x(face); x1 = max_x(face); y0 = min_y(face); y1 = max_y(face)
        local_strips.any? do |strip|
          next false unless x0 >= strip[:x0] - tol && x1 <= strip[:x1] + tol
          shelf_top = full_width_splits.select { |y| y > strip[:y0] + tol }.min || top_bottom
          y0 >= strip[:y0] - tol && y1 <= shelf_top + tol
        end
      end

      name = "#{settings['name_prefix']}01"
      model = Sketchup.active_model
      definition = model.definitions.add(name)
      entities = definition.entities

      # 开间薄板默认材质，可用设置里的 thin_panel_material 修改或留空关闭。
      material_name = settings['thin_panel_material'].to_s.strip
      thin_material = material_name.empty? ? nil : resolve_material(material_name)

      # 新样式：宽边框（大于板厚）拆成 18mm 前饰条 + 18mm 结构板；
      # 背板缩进到两侧板之间，高度截到顶结构板下沿。
      wide_left = left_width > thickness_in + tol
      wide_right = right_width > thickness_in + tol
      wide_top = (outer_y1 - top_bottom) > thickness_in + tol
      back_top = top_bottom

      # 有侧边线的一侧按其线段分段；缺侧边线的一侧从柜底起，按通宽横线分段。
      reference_strips = left_strips.empty? ? right_strips : left_strips
      missing_segments = if reference_strips.empty?
        [[outer_y0, side_top]]
      else
        segs = reference_strips.map { |face| [min_y(face), max_y(face)] }.sort.uniq
        # 分段侧板（被通宽横线切开）止于顶横板下沿；单段侧板则通到自身顶端。
        if segs.length > 1
          segs = segs.map { |z0, z1| [z0, [z1, top_bottom].min] }
                     .select { |z0, z1| z1 > z0 }
        end
        segs[0][0] = outer_y0 unless segs.empty?
        segs
      end
      segments_for = lambda do |strips|
        if strips.empty?
          missing_segments
        else
          # 该侧侧边线画到柜顶时保持通高，不再截到顶横板下沿；
          # 只截断止于顶横板下沿的分段侧板。
          covers_top = strips.any? { |face| max_y(face) >= outer_y1 - tol }
          if split_sides && !covers_top
            strips.map { |face| [min_y(face), [max_y(face), top_bottom].min] }
                  .select { |z0, z1| z1 > z0 }.uniq
          else
            strips.map { |face| [min_y(face), max_y(face)] }.uniq
          end
        end
      end
      left_segments = segments_for.call(left_strips)
      right_segments = segments_for.call(right_strips)

      # 图里的侧板拼接缝可能不止通宽线（例如缝只跨侧板宽度），
      # 用图结论补充分段；与已有边界重合的位置由 split_segments 自动去重。
      if graph
        left_splits = Array(graph.dig('side_splits', 'left')).map { |value| value / MM_PER_INCH }
        right_splits = Array(graph.dig('side_splits', 'right')).map { |value| value / MM_PER_INCH }
        left_segments = GraphGeneration.split_segments(left_segments, left_splits, tol: tol)
        right_segments = GraphGeneration.split_segments(right_segments, right_splits, tol: tol)
        Sulinecad::GenerationTrace.decision('use_structural_graph', {
          'left_splits_mm' => Array(graph.dig('side_splits', 'left')).map { |v| v.round(1) },
          'right_splits_mm' => Array(graph.dig('side_splits', 'right')).map { |v| v.round(1) },
          'left_segments_mm' => left_segments.map { |z0, z1| [(z0 * MM_PER_INCH).round(1), (z1 * MM_PER_INCH).round(1)] },
          'right_segments_mm' => right_segments.map { |z0, z1| [(z0 * MM_PER_INCH).round(1), (z1 * MM_PER_INCH).round(1)] },
          'top_parts' => graph_top_parts ? graph_top_parts.length : 0,
          'evidence' => graph['evidence']
        })
      end

      # 一侧内边线止于底横线、另一侧通到顶横板下沿时，短板按长板处理：
      # 延伸到顶横板下沿，并从前面饰条之后开始（书桌 2026-12-02 纠正）。
      # 被贯穿横线切段的侧板（split_sides）保持分段，不适用此规则。
      inset_short_side = nil
      unless split_sides
        l_top = left_segments.map { |segment| segment[1] }.max
        r_top = right_segments.map { |segment| segment[1] }.max
        if l_top && r_top && (l_top - r_top).abs > tol
          short, tall, side = if l_top < r_top
            [left_segments, right_segments, :left]
          else
            [right_segments, left_segments, :right]
          end
          # 短板顶端落在通宽横线处（内边线被它截断），长板通到顶横板下沿。
          ends_at_split = full_width_splits.any? { |y| (short.last[1] - y).abs <= tol }
          if ends_at_split && (tall.last[1] - top_bottom).abs <= tol
            short[-1][1] = top_bottom
            inset_short_side = side
          end
        end
      end

      # 顶部与底部端带等宽（如都是 50mm）时，底部带也做前饰条，不补底板
      # （饰柜 2026-12-02）。只用于有内部开间的柜体；单开间仍走见光板/底板逻辑。
      top_band = outer_y1 - top_bottom
      first_line_y = horizontal_lines.select { |line| line[:y] > outer_y0 + tol }
                                     .map { |line| line[:y] }.min
      bottom_band = first_line_y ? first_line_y - outer_y0 : 0.0
      symmetric_end_bands = has_internal_dividers &&
        top_band > thickness_in * 1.5 && bottom_band > thickness_in * 1.5 &&
        (top_band - bottom_band).abs <= tol

      # 记录本次生成的关键判断值与阈值：L2 可从「生成记录 + 纠正 diff」
      # 里学到哪些条件组合导致人工改动，而不是只靠最终结果反推。
      Sulinecad::GenerationTrace.decision('style_and_thresholds', {
        'outer_width_mm' => (outer_width * MM_PER_INCH).round(2),
        'outer_height_mm' => (outer_height * MM_PER_INCH).round(2),
        'depth_mm' => settings['depth_mm'].to_f,
        'thickness_mm' => settings['board_thickness_mm'].to_f,
        'top_bottom_mm' => (top_bottom * MM_PER_INCH).round(2),
        'left_covers_top' => left_covers_top,
        'right_covers_top' => right_covers_top,
        'split_sides' => split_sides,
        'wide_left' => wide_left,
        'wide_right' => wide_right,
        'wide_top' => wide_top,
        'has_internal_dividers' => has_internal_dividers,
        'symmetric_end_bands' => symmetric_end_bands,
        'wide_ratio' => Sulinecad::ThresholdLearner.get('wide_ratio'),
        'full_ratio' => Sulinecad::ThresholdLearner.get('full_ratio')
      })

      # 规则数据表的输入：特征（条件判断用）+ 锚点（几何表达式求值用）。
      # 数值仍由这里的代码计算，规则表只负责「什么条件下选哪个值 / 加哪块板」。
      rule_features = {
        'left_strips_empty' => left_strips.empty?,
        'right_strips_empty' => right_strips.empty?,
        'has_internal_dividers' => has_internal_dividers,
        'symmetric_end_bands' => symmetric_end_bands,
        'wide_left' => wide_left,
        'wide_right' => wide_right,
        'split_sides' => split_sides,
        'inset_left' => inset_left,
        'inset_right' => inset_right,
        'wide_top' => wide_top
      }
      rule_anchors = {
        't' => thickness_in,
        'front' => outer_y0,
        'back' => depth_in,
        'outer_x0' => outer_x0,
        'outer_x1' => outer_x1,
        'outer_y1' => outer_y1,
        'outer_width' => outer_width,
        'outer_height' => outer_height,
        'floor' => outer_y0,
        'top' => outer_y1,
        'left_inner' => left_edge,
        'right_inner' => right_edge,
        'left_edge' => left_edge,
        'right_edge' => right_edge,
        'top_x0' => top_x0,
        'top_x1' => top_x1,
        'top_bottom' => top_bottom,
        'top_bottom_t' => top_bottom + thickness_in,
        'band_x0' => inset_left ? left_edge : outer_x0,
        'band_x1' => inset_right ? right_edge : outer_x1,
        'bottom_band' => bottom_band,
        'bottom_band_top' => outer_y0 + bottom_band
      }
      Sulinecad::RuleEngine.context = { 'features' => rule_features, 'anchors' => rule_anchors }

      # 单侧侧边线且无内部竖分隔（单开间）时，缺侧那边背板贴外框边缘；
      # 多开间或两侧都缺（无内边线样式）仍用内边。判定已搬到 sulinecad_rules.json。
      back_x0 = Sulinecad::RuleEngine.value(
        'back_panel_inset', rule_features, rule_anchors, default: left_edge
      )
      add_box(entities, back_x0, right_edge,
              depth_in - thickness_in, depth_in,
              outer_y0, back_top, '背板')
      # 顶部结构：侧板通高时前饰条 + 后层顶横板，侧板止于顶横板下沿时只有通宽横板。
      # 左右内缩的多级判断与板件几何都在规则表里。
      tx0 = Sulinecad::RuleEngine.choose(
        %w[top_board_x0_split top_board_x0_inset top_board_x0_wide],
        rule_features, rule_anchors, default: top_x0
      )
      tx1 = Sulinecad::RuleEngine.choose(
        %w[top_board_x1_inset top_board_x1_wide],
        rule_features, rule_anchors, default: top_x1
      )
      rule_anchors['top_board_x0'] = tx0
      rule_anchors['top_board_x1'] = tx1
      if graph_top_parts
        # 顶板由多段拼接：每段单独生成结构板，不再套用「一整块顶板」规则。
        top_trace_start = Sulinecad::GenerationTrace.board_count
        graph_top_parts.each do |part|
          if wide_top
            add_box(entities, part[:x0], part[:x1], outer_y0, thickness_in,
                    top_bottom, outer_y1, '前饰条')
            add_box(entities, part[:x0], part[:x1], thickness_in, depth_in,
                    top_bottom, top_bottom + thickness_in, '横向板')
          else
            add_box(entities, part[:x0], part[:x1], outer_y0, depth_in,
                    top_bottom, outer_y1, '横向板')
          end
        end
        if Sulinecad::GenerationTrace.active?
          Sulinecad::GenerationTrace.rule(
            'top_panel_graph_split',
            '顶板沿 X 方向由多段拼接，按结构图的拼接组件逐段生成。',
            values: {
              'parts' => graph_top_parts.length,
              'wide_top' => wide_top,
              'top_bottom_mm' => (top_bottom * MM_PER_INCH).round(2)
            },
            refs: {
              'part_ranges_mm' => graph_top_parts.map do |part|
                [(part[:x0] * MM_PER_INCH).round(2), (part[:x1] * MM_PER_INCH).round(2)]
              end,
              'joints' => Array(graph.dig('evidence', 'top', 'joints'))
            },
            board_range: [top_trace_start, Sulinecad::GenerationTrace.board_count - 1]
          )
        end
      else
        Sulinecad::RuleEngine.boards(
          rule_features, rule_anchors,
          ids: %w[top_trim_wide top_board_wide top_board_normal]
        ).each do |spec|
          add_box(entities, spec['x0'], spec['x1'], spec['y0'], spec['y1'],
                  spec['z0'], spec['z1'], spec['name'])
        end
      end

      # 上下端带对称时，底部带做下前饰条（落地柜不需要底板）。判定与几何都在规则表里。
      Sulinecad::RuleEngine.boards(rule_features, rule_anchors,
                                   ids: ['bottom_band_trim']).each do |spec|
        add_box(entities, spec['x0'], spec['x1'], spec['y0'], spec['y1'],
                spec['z0'], spec['z1'], spec['name'])
      end

      if has_side_strips
        trace_start = Sulinecad::GenerationTrace.board_count
        left_segments.each do |z0, z1|
          if left_strips.empty?
            add_box(entities, outer_x0, left_edge, thickness_in, depth_in,
                    z0, z1, '左侧板')
          elsif wide_left
            add_box(entities, outer_x0, left_edge, outer_y0, thickness_in,
                    z0, z1, '前饰条')
            # 宽边框拆出的前饰条保持通顶，后层结构板在被贯穿横线分段时
            # 止于顶横板下沿，不伸进顶横板区域（组件-20261202-225119 纠正）。
            struct_z1 = split_sides ? [z1, top_bottom].min : z1
            add_box(entities, left_edge - thickness_in, left_edge, thickness_in, depth_in,
                    z0, struct_z1, '左侧板')
          else
            y0 = inset_short_side == :left ? thickness_in : outer_y0
            add_box(entities, outer_x0, left_edge, y0, depth_in,
                    z0, z1, '左侧板')
          end
        end
        if wide_left && split_sides && Sulinecad::GenerationTrace.active?
          Sulinecad::GenerationTrace.rule(
            'wide_border_split_side',
            '左侧是宽边框，且侧板被横线分段，所以后层侧板止于顶横板下沿，前饰条仍通到柜顶。',
            values: {
              'side' => 'left',
              'wide_left' => wide_left,
              'split_sides' => split_sides,
              'left_width_mm' => (left_width * MM_PER_INCH).round(2),
              'board_thickness_mm' => settings['board_thickness_mm'].to_f
            },
            refs: {
              'top_bottom_mm' => (top_bottom * MM_PER_INCH).round(2),
              'side_segments_mm' => left_segments.map do |a, b|
                [(a * MM_PER_INCH).round(2), (b * MM_PER_INCH).round(2)]
              end,
              'split_lines_mm' => full_width_splits.map { |y| (y * MM_PER_INCH).round(2) }
            },
            board_range: [trace_start, Sulinecad::GenerationTrace.board_count - 1]
          )
        end

        trace_start = Sulinecad::GenerationTrace.board_count
        right_segments.each do |z0, z1|
          if right_strips.empty?
            add_box(entities, right_edge, outer_x1, thickness_in, depth_in,
                    z0, z1, '右侧板')
          elsif wide_right
            add_box(entities, right_edge, outer_x1, outer_y0, thickness_in,
                    z0, z1, '前饰条')
            add_box(entities, right_edge, right_edge + thickness_in, thickness_in, depth_in,
                    z0, z1, '右侧板')
          else
            y0 = inset_short_side == :right ? thickness_in : outer_y0
            add_box(entities, right_edge, outer_x1, y0, depth_in,
                    z0, z1, '右侧板')
          end
        end
        if wide_right && split_sides && Sulinecad::GenerationTrace.active?
          Sulinecad::GenerationTrace.rule(
            'wide_border_split_side',
            '右侧是宽边框，且侧板被横线分段，所以后层侧板止于顶横板下沿，前饰条仍通到柜顶。',
            values: {
              'side' => 'right',
              'wide_right' => wide_right,
              'split_sides' => split_sides,
              'right_width_mm' => (right_width * MM_PER_INCH).round(2),
              'board_thickness_mm' => settings['board_thickness_mm'].to_f
            },
            refs: {
              'top_bottom_mm' => (top_bottom * MM_PER_INCH).round(2),
              'side_segments_mm' => right_segments.map do |a, b|
                [(a * MM_PER_INCH).round(2), (b * MM_PER_INCH).round(2)]
              end,
              'split_lines_mm' => full_width_splits.map { |y| (y * MM_PER_INCH).round(2) }
            },
            board_range: [trace_start, Sulinecad::GenerationTrace.board_count - 1]
          )
        end

        # 侧边线起点高于柜底时，底部补一段贴外框的侧板，高度到侧边线下方一块板厚处。
        unless left_strips.empty?
          first_y = left_strips.map { |face| min_y(face) }.min
          top = first_y - thickness_in
          add_box(entities, outer_x0, outer_x0 + thickness_in, thickness_in, depth_in,
                  outer_y0, top, '左侧板') if top > outer_y0
        end
        unless right_strips.empty?
          first_y = right_strips.map { |face| min_y(face) }.min
          top = first_y - thickness_in
          add_box(entities, outer_x1 - thickness_in, outer_x1, thickness_in, depth_in,
                  outer_y0, top, '右侧板') if top > outer_y0
        end

        # 底板：位于最下方开间的下沿；没有更低横线时就在 Z=0。
        # 最下方开间下方若还有贴外框下沿的细条（底板线），底板应落在该细条下沿，
        # 而不是开间下沿；否则底板会整体抬高一个板厚。
        base_strip = faces.select do |face|
          span_y(face) <= thickness_in + tol && min_y(face) <= outer_y0 + tol &&
            span_x(face) >= (right_edge - left_edge) - tol
        end.min_by { |face| min_y(face) }
        # 底部带上方若紧邻一条板厚细条（双横线），底板应落在双横线上沿，不改 bottom_z；
        # 只有单线底部带才把底板落到底部细条下沿。
        band_top = faces.select do |face|
          min_y(face) <= outer_y0 + thickness_in * 2 && span_x(face) >= (right_edge - left_edge) - tol
        end.map { |face| max_y(face) }.max
        paired = band_top && faces.any? do |face|
          (min_y(face) - band_top).abs <= tol && span_y(face) <= thickness_in + tol
        end
        base_strip = nil if paired
        # 只有宽边框（侧板拆前饰条+结构板）才把底板落到贴底细条下沿；
        # 板厚宽侧板前伸到线框平面，底板仍在开间下沿（柜底另补板）。
        base_strip = nil unless wide_left || wide_right
        bottom_z = if bottom_line
          bottom_line - thickness_in
        else
          base_strip ? min_y(base_strip) : (bays.map { |face| min_y(face) }.min || outer_y0)
        end
        bottom_z = outer_y0 if bottom_is_door_bay
        # 最低内部横线若是双线细条（本身已是一块横板），不再额外补一块底板，
        # 否则会和「中间横板」叠成 36mm 厚（床头柜 2026-12-02 纠正）。
        # 下格是门仓时底板必须留在柜底，不能省。
        bottom_is_strip = !bottom_is_door_bay && bottom_line && horizontal_strips.any? do |strip|
          (strip[:y0] - bottom_line).abs <= tol || (strip[:y1] - bottom_line).abs <= tol
        end
        add_box(entities, left_edge, right_edge, thickness_in, depth_in - thickness_in,
                bottom_z, bottom_z + thickness_in, '底板') unless bottom_is_strip || symmetric_end_bands

        # 中间横板：CAD 横线细条处；板厚宽时缩进 18mm，非板厚宽时到背板前侧。
        # 即使侧板被贯穿横线切成多段也照样生成：双横线本身就是一块板
        # （酒柜 2026-12-02 纠正：980/998 通宽双线缺中间横板）。
        middle_y1 = left_width > thickness_in + tol ? depth_in - thickness_in : depth_in - thickness_in * 2
        horizontal_strips.each do |strip|
          # 横板落在门后时从前层之后开始，避免和门板叠在一起。
          # 开放格里的横板仍伸到最前面（5 个回归用例的理想件都是 y0=0），
          # A_C8a4fcb18 的 y0=18 属于该柜体的工艺选择，交给案例库，不改规则。
          strip_y0 = if door_rects.any? do |rect|
            strip[:y0] >= rect[:z0] - tol && strip[:y1] <= rect[:z1] + tol
          end
            thickness_in
          else
            outer_y0
          end
          add_box(entities, left_edge, right_edge, strip_y0, middle_y1,
                  strip[:y0], strip[:y1], '中间横板')
        end

        unless split_sides
          # 内宽通宽横线（纵向分隔线）上沿补一块横板：两侧板之间、到背板前侧。
          # 这类线在 CAD 里是单线，不会出现在 faces 的细条面里，只能从 segments 识别。
          full_width_splits.each do |y|
            next if y <= outer_y0 + thickness_in + tol
            # 底板已在该线（及其上沿板厚处）生成，不能再补同位置横板。
            next if (y - bottom_z).abs <= tol || (y - bottom_z - thickness_in).abs <= tol
            # 成对双横线/细条面已各自生成过横板，单线才在这里补，避免重复板件。
            next if local_strips.any? { |s| (s[:y0] - y).abs <= tol || (s[:y1] - y).abs <= tol }
            next if horizontal_strips.any? { |s| (s[:y0] - y).abs <= tol || (s[:y1] - y).abs <= tol }
            # 只有贴柜底的通宽带上沿才补横板：它把底部区域与上方开间分开。
            # 中部通宽带上下已有横板/开间边界，再补会多出板件。
            next unless faces.any? do |face|
              (max_y(face) - y).abs <= tol &&
                span_x(face) >= (right_edge - left_edge) - tol &&
                min_y(face) <= outer_y0 + thickness_in * 2
            end
            add_box(entities, left_edge, right_edge, thickness_in, depth_in - thickness_in,
                    y, y + thickness_in, '中间横板')
          end

          # 下层为开放段、开间都坐在 elevated 底板上时，柜底补一块底板。
          # 160mm 左右的矮段是踢脚线不补；较高（约 180mm 以上）的开放段才补。
          # 但开放段超过柜高一半时是书桌/工作台的腿部空间（书桌3 纠正，2026-12-02），
          # 不再补底板，否则会把开放空间封死。
          # 有通宽横板时与其同深，否则到背板前侧。
          if (bottom_z - outer_y0) > thickness_in * 10 &&
             (bottom_z - outer_y0) <= (outer_y1 - outer_y0) * 0.5 &&
             bays.any? && bays.all? { |face| min_y(face) >= bottom_z - tol }
            lower_shelf = horizontal_strips.select do |strip|
              strip[:y0] > outer_y0 + tol &&
                bays.all? { |face| min_y(face) >= strip[:y1] - tol }
            end.min_by { |strip| strip[:y0] }
            base_y1 = lower_shelf ? middle_y1 : depth_in - thickness_in
            add_box(entities, left_edge, right_edge, outer_y0, base_y1,
                    outer_y0, outer_y0 + thickness_in, '')
          end
        end

        # 开间薄板：分段侧边线时全部生成；否则只保留上沿为顶横线或横板上沿者。
        door_bays = []
        if split_sides
          # 分段侧板时，开间下沿必须落在柜底、通宽分界或已有横板上才做门板；
          # 落在单条局部横线（搁板）上的开间是开放格，不补门板
          # （顶柜 2026-12-02 纠正：760 线以上是开放搁板，不是门）。
          shelf_bottoms = horizontal_strips.flat_map { |strip| [strip[:y0], strip[:y1]] } +
                          local_strips.flat_map { |strip| [strip[:y0], strip[:y1]] }
          bays.each do |face|
            z1 = [max_y(face), top_bottom].min
            next if z1 <= min_y(face)
            bottom = min_y(face)
            supported = (bottom - outer_y0).abs <= tol ||
                        full_width_splits.any? { |y| (y - bottom).abs <= tol } ||
                        shelf_bottoms.any? { |y| (y - bottom).abs <= tol }
            next unless supported
            door_bays << face
            add_box(entities, min_x(face), max_x(face), outer_y0, thickness_in,
                    min_y(face), z1, '格子薄板', thin_material)
          end
        else
          # 开间上沿：顶横线下沿、局部双横线上沿，以及通宽横线。
          # 通宽横线（如 Y=2100 的单线）也是可见的行分界，它下面的开间同样要补门板，
          # 否则「横线只画到侧板内边」的图会只给最上面一行生成门板。
          # 最低那条通宽横线若是底板线（贴着柜底），说明下方没有踢脚带，
          # 这一带通常是开放格，不补门板；只有更高的横线才当作门板行分界。
          door_row_tops = []
          if full_width_splits.length > 1 && full_width_splits.min > thickness_in * 1.5
            door_row_tops = full_width_splits - [full_width_splits.min]
          end
          valid_tops = [top_bottom] + horizontal_strips.map { |strip| strip[:y0] } + door_row_tops
          bays.each do |face|
            next unless valid_tops.any? { |top| (max_y(face) - top).abs <= tol }
            z1 = [max_y(face), top_bottom].min
            next if z1 <= min_y(face)
            door_bays << face
            add_box(entities, min_x(face), max_x(face), outer_y0, thickness_in,
                    min_y(face), z1, '格子薄板', thin_material)
          end
        end

        # 门板行底部对着开放区时，开放区上方缺一块承托板
        # （酒柜中部通高开放格 2026-12-02 纠正：1498 线以上是门板，下面是开放格）。
        # 通宽线做通宽结构板；局部线只做该行门板宽度，并作为开放格的可见横板。
        # 已有横板（底板 / 中间横板 / 顶板）的 Z 区间：门板行底部若已经压在这些板上，
        # 不再重复补板，否则会和已有板叠成 36mm 厚。
        existing_shelves = entities.grep(Sketchup::Group).filter_map do |group|
          bounds = group.bounds
          # 前层门板 / 前饰条只有一块板厚深，排除；横板通常延伸到背板前侧。
          next if bounds.max.y - bounds.min.y <= thickness_in + tol
          span_z = bounds.max.z - bounds.min.z
          next if span_z > thickness_in + tol || span_z <= tol
          [bounds.min.z, bounds.max.z, bounds.min.x, bounds.max.x]
        end
        # 局部双横线的横板在开间循环之后才生成，先按数据补进来，
        # 避免门板行底部压在它上面时又补一块叠成 36mm。
        local_strips.each do |strip|
          existing_shelves << [strip[:y0], strip[:y1], strip[:x0], strip[:x1]]
        end
        # 按容差合并浮点误差导致的近似同一高度，避免同一行补出两块板。
        door_bottoms = door_bays.map { |face| min_y(face) }
                                 .group_by { |value| (value / tol).round }
                                 .map { |_key, values| values.min }
        # 立板去重跨所有门板行：同一面竖线可能被多行门板分别处理，
        # 逐行重置会补出两块完全相同的见光板（A_C8a4fcb18 纠正）。
        seen_walls = []
        door_bottoms.each do |y|
          next if y <= outer_y0 + thickness_in + tol || y >= top_bottom - tol
          row = door_bays.select { |face| (min_y(face) - y).abs <= tol }
          next if row.empty?
          full_width = full_width_splits.any? { |split| (split - y).abs <= tol }
          # 下方同一列也是门板 → 两排门之间的分界，中间横板逻辑已处理；
          # 下方同一列是开放格的才需要承托板（16-49-25 顶部门行只补开放那一列）。
          ranges = row.reject do |face|
            door_bays.any? do |other|
              next false unless (max_y(other) - y).abs <= tol
              # 必须真正压在这列下方，仅贴边不算（16-49-25 第 4 列左边是门板列）。
              ([max_x(other), max_x(face)].min - [min_x(other), min_x(face)].max) > tol
            end
          end.map { |face| [min_x(face), max_x(face)] }
          # 通宽分界线上，顶面落在该线的开放格也要承托板（16-35-14 开放格顶）。
          # 用 faces：通宽开放格可能因为太宽而不在 bays 里，但顶面仍需承托。
          if full_width
            faces.each do |face|
              next unless (max_y(face) - y).abs <= tol
              next if door_bays.any? { |door_face| door_face.equal?(face) }
              next if left_strips.include?(face) || right_strips.include?(face)
              next unless span_y(face) > thickness_in * 2
              ranges << [min_x(face), max_x(face)]
            end
          end
          next if ranges.empty?
          merged = []
          ranges.sort_by(&:first).each do |x0, x1|
            if merged.any? && x0 <= merged.last[1] + tol
              merged.last[1] = [merged.last[1], x1].max
            else
              merged << [x0, x1]
            end
          end
          merged.each do |board_x0, board_x1|
            covered = existing_shelves.any? do |z0, z1, sx0, sx1|
              ((z1 - y).abs <= tol || (z0 - y).abs <= tol) &&
                sx0 <= board_x1 + tol && sx1 >= board_x0 - tol
            end
            next if covered
            # M3-2：读结构图的空间边界作为证据（哪块板 / 哪条线围住这个空间）。
            # 判定仍以生成端为准：开门线与板线在几何上可能完全相同，图上无法单独
            # 区分，强行用 board_missing 会误删「顶部短门承托板」等已纠正的板。
            region = graph_region_at_top(support_graph, y * MM_PER_INCH,
                                         board_x0 * MM_PER_INCH, board_x1 * MM_PER_INCH)
            trace_structural_support('top', region, board_x0, board_x1, y)
            add_box(entities, board_x0, board_x1, thickness_in, depth_in - thickness_in,
                    y, y + thickness_in, full_width ? '' : '见光板')
            existing_shelves << [y, y + thickness_in, board_x0, board_x1]
          end
        end

        # 开放格（无门开间）与门板开间共用竖线时，在门板一侧补一块 18mm 立板，
        # 让开放格有可见侧壁（酒柜中部开放格 / 短门上方开放格 2026-12-02 纠正）。
        # 立板高度取相邻门板行的门板高度：从该行底板上沿到门板顶，
        # 这样短门上方的高开放格也能补到全高（16-49-25 纠正）。
        # 用 original_bays：被局部横板压掉薄板的开放格已从 bays 里移除，
        # 但它们仍需可见侧壁（A_C4b97ded1：开放格侧板缺失）。
        open_bays = original_bays.reject { |face| door_bays.any? { |door_face| door_face.equal?(face) } }
        open_bays.each do |open_face|
          [[min_x(open_face), :left], [max_x(open_face), :right]].each do |x, side|
            # 柜体侧板已经占住外框，不需要再补。
            next if x <= left_edge + tol || x >= right_edge - tol
            # 与开放格共用这条竖线、且高度重叠最多的门板开间。
            candidates = door_bays.select do |face|
              side == :left ? (max_x(face) - x).abs <= tol : (min_x(face) - x).abs <= tol
            end
            door_face = candidates.max_by do |face|
              [max_y(face), max_y(open_face)].min - [min_y(face), min_y(open_face)].max
            end
            next unless door_face
            overlap = [max_y(door_face), max_y(open_face)].min -
                      [min_y(door_face), min_y(open_face)].max
            next if overlap <= thickness_in
            # 立板从门板行底板上沿开始，避免和底板 / 承托板叠成两层。
            z0 = [min_y(door_face), outer_y0 + thickness_in].max
            entities.grep(Sketchup::Group).each do |group|
              bounds = group.bounds
              next unless (bounds.min.z - min_y(door_face)).abs <= tol
              next unless bounds.max.z - bounds.min.z <= thickness_in + tol
              next if bounds.max.y - bounds.min.y <= thickness_in + tol
              next unless bounds.min.x <= x + tol && bounds.max.x >= x - tol
              z0 = [z0, bounds.max.z].max
            end
            z1 = [max_y(door_face), top_bottom].min
            next if z1 <= z0 + tol
            key = [side, x.round(4), z0.round(4), z1.round(4)]
            next if seen_walls.include?(key)
            seen_walls << key
            if side == :left
              add_box(entities, x - thickness_in, x, thickness_in, depth_in - thickness_in,
                      z0, z1, '见光板')
            else
              add_box(entities, x, x + thickness_in, thickness_in, depth_in - thickness_in,
                      z0, z1, '见光板')
            end
          end
        end

        # 单条局部横线压在门板行上沿、上方还有开间时，先判断门板究竟在哪一行：
        # - 上方开间本身就是完整门板行（顶到柜顶 / 通宽分界 / 横板）→ 门板在上方，
        #   下方这一格是开放壁龛：撤掉它误判的前层薄板，中段壁龛再补可见承托板
        #   （16-05-43 酒柜：1516..1766 开放格 + 1766..1784 见光板）。
        # - 上方只是被单线继续分格的开放搁板（顶沿仍是一条局部单线）→ 门板留在下方
        #   （顶柜 2026-12-02：760 线以下是小门，上面是开放搁板）。
        strip_lines = local_strips.flat_map { |strip| [strip[:y0], strip[:y1]] }
        door_row_top = lambda do |face|
          row_top = [max_y(face), top_bottom].min
          (row_top - top_bottom).abs <= tol ||
            full_width_splits.any? { |split| (split - row_top).abs <= tol } ||
            horizontal_strips.any? { |strip| (strip[:y1] - row_top).abs <= tol }
        end
        door_bays.each do |door_face|
          top = max_y(door_face)
          next if (top - top_bottom).abs <= tol
          line_group = line_groups.find do |group|
            group[:lines].length == 1 && (group[:y] - top).abs <= tol
          end
          next unless line_group
          line = line_group[:lines].first
          width = line[:x1] - line[:x0]
          next unless width > thickness_in && width < outer_width * Sulinecad::ThresholdLearner.get('full_ratio')
          next if strip_lines.any? { |y| (y - top).abs <= tol }
          above = open_bays.select do |face|
            (min_y(face) - top).abs <= tol &&
              min_x(face) <= max_x(door_face) + tol &&
              max_x(face) >= min_x(door_face) - tol
          end
          next if above.empty?

          unless above.all? { |face| door_row_top.call(face) }
            # 上方仍是开放搁板行（顶沿还是局部单线）：门板留在下方，
            # 只在这条线的下沿补承托板（顶柜 2026-12-02）。
            region = graph_region_at_bottom(support_graph, top * MM_PER_INCH,
                                            min_x(door_face) * MM_PER_INCH, max_x(door_face) * MM_PER_INCH)
            trace_structural_support('bottom', region, min_x(door_face), max_x(door_face), top)
            add_box(entities, min_x(door_face), max_x(door_face),
                    thickness_in, depth_in - thickness_in,
                    top - thickness_in, top, '')
            next
          end

          # 门板在上方：撤掉下方这一格误判的前层薄板。
          panel = entities.grep(Sketchup::Group).find do |group|
            next false unless group.name.to_s == '格子薄板'
            bounds = group.bounds
            (bounds.min.x - min_x(door_face)).abs <= tol &&
              (bounds.max.x - max_x(door_face)).abs <= tol &&
              (bounds.min.z - min_y(door_face)).abs <= tol &&
              (bounds.max.z - [max_y(door_face), top_bottom].min).abs <= tol
          end
          panel.erase! if panel
          # 壁龛悬在中段（不贴柜底）时，它顶面需要可见承托板；底排不补。
          if (min_y(door_face) - outer_y0).abs > tol
            region = graph_region_at_top(support_graph, top * MM_PER_INCH,
                                         min_x(door_face) * MM_PER_INCH, max_x(door_face) * MM_PER_INCH)
            if GraphGeneration.board_on_side?(region, 'top')
              trace_structural_support('top', region, min_x(door_face), max_x(door_face), top,
                                       '壁龛顶面已有板，不补承托板')
            else
              add_box(entities, min_x(door_face), max_x(door_face),
                      thickness_in, depth_in - thickness_in,
                      top, top + thickness_in, '见光板')
              trace_structural_support('top', region, min_x(door_face), max_x(door_face), top,
                                       '壁龛顶面只有线，补见光板')
            end
          end
          # 上方开间补前层门板。
          above.each do |face|
            add_box(entities, min_x(face), max_x(face), outer_y0, thickness_in,
                    min_y(face), [max_y(face), top_bottom].min, '', thin_material)
          end
        end
      else
        # 组件#2 样式：侧板与底板缩进在前面薄板之后，侧板通到柜体背面。
        add_box(entities, outer_x0, left_edge, thickness_in, depth_in,
                outer_y0, top_bottom, '左侧板')
        add_box(entities, right_edge, outer_x1, thickness_in, depth_in,
                outer_y0, top_bottom, '右侧板')
        add_box(entities, left_edge, right_edge, thickness_in, depth_in - thickness_in,
                outer_y0, outer_y0 + thickness_in, '底板') unless symmetric_end_bands
        bays.each do |face|
          add_box(entities, min_x(face), max_x(face), outer_y0, thickness_in,
                  min_y(face), [max_y(face), top_bottom].min, '格子薄板', thin_material)
        end
      end

      # 局部双横线对应的横板，深度到背板前侧。
      local_strips.each do |strip|
        add_box(entities, strip[:x0], strip[:x1], outer_y0, depth_in - thickness_in,
                strip[:y0], strip[:y1], '中间横板')
      end

      # 开间内的单条局部横线（非双横线、非通宽）：该处补一块横板，
      # 被它分开的上半开间补薄板，下半保持开放。
      if has_internal_dividers
        strip_lines = local_strips.flat_map { |strip| [strip[:y0], strip[:y1]] }
        single_lines = line_groups.select do |group|
          group[:lines].length == 1 &&
            group[:y] > outer_y0 + thickness_in + tol &&
            group[:y] < top_bottom - tol
        end.map { |group| group[:lines].first }.select do |line|
          width = line[:x1] - line[:x0]
          width > thickness_in && width < outer_width * Sulinecad::ThresholdLearner.get('full_ratio') &&
            strip_lines.none? { |y| (y - line[:y]).abs <= tol }
        end
        single_lines.each do |line|
          # 仅处理被局部横板压掉薄板的开间里的单线；普通开间里的悬空线不生成板件。
          next unless local_strips.any? do |strip|
            line[:x0] >= strip[:x0] - tol && line[:x1] <= strip[:x1] + tol &&
              line[:y] > strip[:y1] - tol
          end
          next unless original_bays.any? do |face|
            min_x(face) <= line[:x0] + tol && max_x(face) >= line[:x1] - tol &&
              min_y(face) < line[:y] + tol && max_y(face) > line[:y] - tol
          end
          top = full_width_splits.select { |y| y > line[:y] + tol }.min || top_bottom
          add_box(entities, line[:x0], line[:x1], thickness_in, depth_in - thickness_in,
                  line[:y], line[:y] + thickness_in, '')
          # 上半开间若被内部竖线分成多列，按列拆成多块薄板；整块会跨过竖分隔，
          # 和 CAD 的逐列门板不一致（A_C58ec5a76：酒柜上部三列被并成一块）。
          upper_faces = faces.select do |face|
            (min_y(face) - line[:y]).abs <= tol &&
              span_y(face) > thickness_in &&
              max_x(face) > line[:x0] + tol && min_x(face) < line[:x1] - tol
          end.sort_by { |face| min_x(face) }
          if upper_faces.empty?
            add_box(entities, line[:x0], line[:x1], outer_y0, thickness_in,
                    line[:y], top, '', thin_material)
          else
            cursor = line[:x0]
            upper_faces.each do |face|
              fx0 = min_x(face)
              fx1 = max_x(face)
              # 未被上面开间覆盖的空隙仍补整高薄板，保持原来的整段覆盖。
              add_box(entities, cursor, fx0, outer_y0, thickness_in,
                      line[:y], top, '', thin_material) if fx0 > cursor + tol
              add_box(entities, fx0, fx1, outer_y0, thickness_in,
                      line[:y], [max_y(face), top].min, '', thin_material)
              cursor = [cursor, fx1].max
            end
            add_box(entities, cursor, line[:x1], outer_y0, thickness_in,
                    line[:y], top, '', thin_material) if cursor < line[:x1] - tol
          end
        end
      end

      # 单开间见光板：从底板上沿到顶横板下沿的前饰面。
      if bottom_line && bottom_line > outer_y0 + thickness_in
        # 内边线通到顶时，两侧板占住前层，见光板只覆盖内宽；
        # 内边线止于底板线时，见光板通宽，两侧板退到前层之后并通到顶横板下沿。
        side_reaches_top = !left_strips.empty? && !right_strips.empty? &&
          (left_strips + right_strips).all? { |face| max_y(face) >= top_bottom - tol }
        # 单侧侧边线：收到有侧边线那一侧的内边；两侧都有时沿用侧边线是否通顶的判断。
        if left_strips.empty? || right_strips.empty?
          trim_x0 = left_strips.empty? ? outer_x0 : left_edge
          trim_x1 = right_strips.empty? ? outer_x1 : right_edge
        else
          trim_x0 = side_reaches_top ? left_edge : outer_x0
          trim_x1 = side_reaches_top ? right_edge : outer_x1
        end
        add_box(entities, trim_x0, trim_x1, outer_y0, thickness_in,
                bottom_line - thickness_in, top_bottom, '见光板', thin_material) if door_rects.empty?

        unless side_reaches_top
          entities.grep(Sketchup::Group).select { |g| %w[左侧板 右侧板].include?(g.name) }.each do |g|
            b = g.bounds
            x0 = b.min.x; x1 = b.max.x; side_name = g.name
            g.erase!
            missing_side = (side_name == '左侧板' && left_strips.empty?) ||
                           (side_name == '右侧板' && right_strips.empty?)
            if missing_side
              # 缺侧边线的一侧只在上方开间区域补板：从底板上沿起，且不压到背板。
              add_box(entities, x0, x1, thickness_in, depth_in - thickness_in,
                      bottom_z, top_bottom, side_name)
            elsif left_strips.empty? || right_strips.empty?
              # 单侧侧边线时，有侧边线的一侧保持前伸到线框平面。
              add_box(entities, x0, x1, outer_y0, depth_in,
                      outer_y0, top_bottom, side_name)
            else
              # 两侧都有侧边线但内边线未通顶：侧板后退到板厚之后。
              add_box(entities, x0, x1, thickness_in, depth_in,
                      outer_y0, top_bottom, side_name)
            end
          end
        end
      end

      # 重复线段围出的闭合矩形 = 门/抽屉面，只占该矩形范围的前层。
      # 注意：普通由外框 + 侧板线 + 层板线围出的格子不算门，否则整个柜体都是门；
      # 只有同一位置画了两遍（线段重叠）的矩形才当作单独画的门板轮廓。
      door_rects.each do |rect|
        add_box(entities, rect[:x0], rect[:x1], outer_y0, thickness_in,
                rect[:z0], rect[:z1], '见光板', thin_material)
      end

      # 学习出来的 add_board 规则（scope=global）：主结构生成完后统一追加。
      # 按 id 限定的内置规则（顶部饰条 / 横板 / 底部饰条）已在各自位置执行，
      # 没有 scope 标记，不会在这里重复生成。
      Sulinecad::RuleEngine.boards(rule_features, rule_anchors)
                              .select { |spec| spec['scope'].to_s == 'global' }
                              .each do |spec|
        add_box(entities, spec['x0'], spec['x1'], spec['y0'], spec['y1'],
                spec['z0'], spec['z1'], spec['name'])
      end

      origin_x, origin_y, origin_z = origin
      # 板件坐标已归一化到外框左下角，这里按原始偏移放回，使柜体与线框对齐。
      transform = Geom::Transformation.translation(
        Geom::Vector3d.new(origin_x + shift_x, origin_y + shift_y,
                           origin_z + BASE_HEIGHT_MM / MM_PER_INCH)
      )
      instance = model.active_entities.add_instance(definition, transform)
      instance.name = name
      # 柜体主体材质：实例层级 + 各板件组层级都要写。
      # 组层级材质让纠正报告 / 案例库能读出真实材质；格子薄板已有自身材质，不覆盖。
      body_name = settings['body_material'].to_s.strip
      body_material = body_name.empty? ? nil : resolve_material(body_name)
      if body_material
        definition.entities.grep(Sketchup::Group).each do |group|
          group.material = body_material unless group.material
        end
        instance.material = body_material
      end

      boards = definition.entities.grep(Sketchup::Group).length
      DebugLog.log("cabinet #{name}: side_strips=#{has_side_strips} left=#{left_width * MM_PER_INCH}mm " \
                   "right=#{right_width * MM_PER_INCH}mm boards=#{boards}")
      Sulinecad::RuleEngine.clear_context
      instance
    rescue StandardError
      Sulinecad::RuleEngine.clear_context
      raise
    end

    # 重复/部分重叠的线段围出的闭合矩形（CAD 里单独画的门板 / 抽屉面）。
    # 只认「同一位置画了两遍」的矩形：普通由外框 + 侧板线 + 层板线围出的格子不算，
    # 否则整个柜体都会被当成门。返回 [{ x0:, x1:, z0:, z1: }, ...]。
    def self.detect_door_rects(segments, thickness_in, tol, outer_width, outer_height)
      verticals = []
      horizontals = []
      segments.each do |p1, p2|
        if (p1[0] - p2[0]).abs <= tol
          lo, hi = [p1[1], p2[1]].minmax
          verticals << { x: (p1[0] + p2[0]) / 2.0, z0: lo, z1: hi } if hi - lo > thickness_in
        elsif (p1[1] - p2[1]).abs <= tol
          lo, hi = [p1[0], p2[0]].minmax
          horizontals << { y: (p1[1] + p2[1]) / 2.0, x0: lo, x1: hi } if hi - lo > thickness_in
        end
      end

      # 同一 x 上两条竖线重叠的区间 → 候选矩形的左右边。
      overlaps = []
      verticals.group_by { |v| (v[:x] / tol).round }.each_value do |group|
        group.combination(2) do |a, b|
          z0 = [a[:z0], b[:z0]].max
          z1 = [a[:z1], b[:z1]].min
          next if z1 - z0 <= thickness_in * 2
          overlaps << { x: (a[:x] + b[:x]) / 2.0, z0: z0, z1: z1 }
        end
      end

      rects = []
      overlaps.combination(2) do |a, b|
        x0, x1 = [a[:x], b[:x]].minmax
        next if x1 - x0 <= thickness_in * 2
        z0 = [a[:z0], b[:z0]].max
        z1 = [a[:z1], b[:z1]].min
        next if z1 - z0 <= thickness_in * 2
        # 整个外框被重复画一遍时不算门。
        next if x1 - x0 >= outer_width * Sulinecad::ThresholdLearner.get('full_ratio') && z1 - z0 >= outer_height * 0.9
        # 上下边必须有横线跨过矩形宽度。
        edge = lambda do |y|
          horizontals.any? do |h|
            (h[:y] - y).abs <= tol && h[:x0] <= x0 + tol && h[:x1] >= x1 - tol
          end
        end
        next unless edge.call(z0) && edge.call(z1)
        rects << { x0: x0, x1: x1, z0: z0, z1: z1 }
      end
      rects.uniq
    end

    # 统一入口：先按规则表删板 / 改写坐标，再交给原始建板逻辑。
    def self.add_box(entities, x0, x1, y0, y1, z0, z1, name, material = nil)
      context = Sulinecad::RuleEngine.context
      coords = [x0, x1, y0, y1, z0, z1]
      # 序号只前进一次：删板与改坐标规则看到的是同一块板。
      ordinal = Sulinecad::RuleEngine.board_ordinal(name, context)
      if Sulinecad::RuleEngine.remove_board?(name, coords, context, ordinal: ordinal)
        DebugLog.log("add_box: removed by rule #{name} " \
                     "#{coords.map { |v| (v * MM_PER_INCH).round(2) }.inspect}")
        return nil
      end
      coords = Sulinecad::RuleEngine.apply_fields(name, coords, context, ordinal: ordinal)
      add_box_raw(entities, *coords, name, material)
    end

    def self.add_box_raw(entities, x0, x1, y0, y1, z0, z1, name, material = nil)
      return nil if x1 <= x0 || y1 <= y0 || z1 <= z0
      # 同一位置、同名板件只保留一块：不同分支重复计算时避免叠出重复板
      # （A_C8a4fcb18 纠正：同一面竖线补了两块完全相同的见光板）。
      duplicate = entities.grep(Sketchup::Group).find do |existing|
        existing.name.to_s == name.to_s &&
          same_box?(existing.bounds, x0, x1, y0, y1, z0, z1)
      end
      if duplicate
        DebugLog.log("add_box: skip duplicate #{name} " \
                     "#{[x0, x1, y0, y1, z0, z1].map { |v| (v * MM_PER_INCH).round(2) }.inspect}")
        return duplicate
      end
      group = entities.add_group
      points = [
        Geom::Point3d.new(x0, y0, z0),
        Geom::Point3d.new(x1, y0, z0),
        Geom::Point3d.new(x1, y1, z0),
        Geom::Point3d.new(x0, y1, z0)
      ]
      face = group.entities.add_face(*points)
      return nil unless face
      # add_face 的法线方向不固定，pushpull 正数沿法线挤出；按符号修正。
      distance = face.normal.z >= 0 ? (z1 - z0) : (z0 - z1)
      face.pushpull(distance)
      group.name = name
      group.material = material if material
      # 生成依据：记录每块板的尺寸和产生它的代码位置，随柜体实例保存。
      if defined?(Sulinecad::GenerationTrace) && Sulinecad::GenerationTrace.active?
        b = group.bounds
        bounds = [b.min.x, b.min.y, b.min.z, b.max.x, b.max.y, b.max.z]
                 .map { |v| (v * MM_PER_INCH).round(2) }
        location = caller_locations(2, 1).first
        source = location ? "#{File.basename(location.path)}:#{location.lineno}" : nil
        Sulinecad::GenerationTrace.board(name, bounds, source)
      end
      group
    end

    # 判断已有板件与待添加板件是否同一位置（0.05mm 容差）。
    def self.same_box?(bounds, x0, x1, y0, y1, z0, z1)
      limit = 0.05 / MM_PER_INCH
      [[bounds.min.x, x0], [bounds.max.x, x1],
       [bounds.min.y, y0], [bounds.max.y, y1],
       [bounds.min.z, z0], [bounds.max.z, z1]].all? do |actual, wanted|
        (actual - wanted).abs <= limit
      end
    end

    # 优先复用模型里已有的同名材质；没有则新建，并为已知材质补上默认颜色。
    def self.resolve_material(name)
      materials = Sketchup.active_model.materials
      material = materials[name]
      unless material
        material = materials.add(name)
        rgb = MATERIAL_COLORS[name]
        material.color = Sketchup::Color.new(*rgb) if rgb
      end
      material
    end

    def self.span_x(face) = max_x(face) - min_x(face)
    def self.span_y(face) = max_y(face) - min_y(face)
    def self.min_x(face) = face.map { |p| p[0] }.min
    def self.max_x(face) = face.map { |p| p[0] }.max
    def self.min_y(face) = face.map { |p| p[1] }.min
    def self.max_y(face) = face.map { |p| p[1] }.max

    # 同层横板被竖隔板切段时，工艺口径是「一块连续板」。
    # CAD 里这类横板会画成两段，中间正好空出一个板厚（竖隔板占位），
    # 于是生成端会得到两块中间缺 18mm 的横板。这里把这种两段合并成一段：
    #   条件 = 同一 y 范围 + 从左到右相邻，且 x 间隔是 0（零厚度分割线）
    #   或一个板厚（竖隔板占位），都在容差内。
    # 间隔更大的两段不动，避免把真正分开的两块搁板粘在一起。
    def self.merge_continuous_strips(strips, thickness_in, tol)
      return strips if strips.length < 2
      return strips if thickness_in <= 0 || tol <= 0

      groups = strips.group_by do |strip|
        [(strip[:y0] / tol).round, (strip[:y1] / tol).round]
      end
      heads = {}
      consumed = {}
      groups.each_value do |group|
        sorted = group.sort_by { |strip| strip[:x0] }
        chain = []
        flush = lambda do
          next if chain.empty?

          if chain.length > 1
            merged = chain.first.merge
            merged[:x1] = chain.last[:x1]
            heads[chain.first.object_id] = merged
            chain.drop(1).each { |strip| consumed[strip.object_id] = true }
          end
          chain = []
        end
        sorted.each do |strip|
          if chain.empty?
            chain << strip
          else
            # 两种切段方式都算连续板：直接相接（零厚度分割线，gap≈0）、
            # 或中间正好空出一个板厚（竖隔板占位，gap≈板厚）。更大的间隔
            # 是真正分开的两块搁板，不合并。
            gap = strip[:x0] - chain.last[:x1]
            if gap >= -tol && gap <= thickness_in + tol
              chain << strip
            else
              flush.call
              chain << strip
            end
          end
        end
        flush.call
      end

      # 保持原有顺序：合并后的板放在链首的位置。
      strips.each_with_object([]) do |strip, out|
        next if consumed[strip.object_id]

        out << (heads[strip.object_id] || strip)
      end
    end

    # 设置项 merge_continuous_shelves：默认开启；设为 false 可关闭合并，
    # 用于一张图里并排多个柜体、同高度搁板不该连成一块的场合。
    def self.merge_shelves?(settings)
      value = settings['merge_continuous_shelves']
      value.nil? ? true : value != false
    end

    # 结构图接管生成的总开关，默认关闭。关闭时生成路径与旧版完全一致。
    def self.use_structural_graph?(settings)
      settings['use_structural_graph'] == true
    end

    # 结构分析对超大图纸可能很慢，超过上限时跳过，避免放置柜体时卡住。
    GRAPH_MAX_SEGMENTS = 1500

    # 开关打开时把线框交给结构分析，返回归一化到 (0,0) 的拆板指令。
    # 任何异常都退回 nil，让生成端走原有逻辑，不影响出图。
    def self.graph_directives_for(segments, settings)
      return nil if segments.nil? || segments.length < 4
      if segments.length > GRAPH_MAX_SEGMENTS
        DebugLog.log("graph directives skipped: segments=#{segments.length} > #{GRAPH_MAX_SEGMENTS}")
        return nil
      end

      mm = segments.map do |a, b|
        [[a[0] * MM_PER_INCH, a[1] * MM_PER_INCH], [b[0] * MM_PER_INCH, b[1] * MM_PER_INCH]]
      end
      report = StructuralAnalyzer.analyze(mm, depth_mm: settings['depth_mm'].to_f)
      directives = GraphGeneration.directives(report)
      # 分析端按线段最小角归一化，生成端按闭合面最小角归一化。两者通常一致，
      # 但悬空标注线会让原点不同，这里统一减掉分析端原点。
      bounds = report.dig('input', 'bounds') || {}
      shift = [bounds['x0'].to_f, bounds['y0'].to_f]
      shift_directives(directives, shift[0], shift[1])
    rescue StandardError => e
      DebugLog.log("graph directives failed: #{e.class}: #{e.message}")
      nil
    end

    def self.shift_directives(directives, dx, dy)
      shifted = {
        'side_splits' => {
          'left' => Array(directives['side_splits']['left']).map { |value| value - dy },
          'right' => Array(directives['side_splits']['right']).map { |value| value - dy }
        },
        'top_parts' => nil,
        'enclosure_regions' => shift_regions(directives['enclosure_regions'], dx, dy),
        'evidence' => directives['evidence']
      }
      if directives['top_parts']
        shifted['top_parts'] = directives['top_parts'].map do |part|
          {
            'x0' => part['x0'] - dx, 'x1' => part['x1'] - dx,
            'y0' => part['y0'] - dy, 'y1' => part['y1'] - dy
          }
        end
      end
      shifted
    end

    def self.shift_regions(regions, dx, dy)
      Array(regions).map do |region|
        region.merge(
          'x0' => region['x0'].to_f - dx,
          'x1' => region['x1'].to_f - dx,
          'y0' => region['y0'].to_f - dy,
          'y1' => region['y1'].to_f - dy
        )
      end
    end

    # 结构图参与「承托板」判断的单独开关：结构图打开时才生效，默认开启。
    # 设成 false 可只关闭这一项、继续使用 M3-1 的侧板 / 顶板接管。
    def self.structural_support_boards?(settings)
      value = settings['structural_support_boards']
      value.nil? ? true : value != false
    end

    # 用一条水平边界找回「下沿就是这条线」的空间（短门上沿 / 开放区底部）。
    def self.graph_region_at_bottom(graph, y_mm, x0_mm, x1_mm, tol_mm = 1.0)
      return nil unless graph

      Array(graph['enclosure_regions']).select do |region|
        (region['y0'].to_f - y_mm).abs <= tol_mm &&
          [region['x1'].to_f, x1_mm].min - [region['x0'].to_f, x0_mm].max > tol_mm
      end.max_by do |region|
        [region['x1'].to_f, x1_mm].min - [region['x0'].to_f, x0_mm].max
      end
    end

    # 记录承托板判断：补 / 不补都要能定位到空间、边与 CAD 线段证据。
    def self.trace_structural_support(side, region, x0_in, x1_in, y_in, text = nil)
      return unless Sulinecad::GenerationTrace.active?

      values = {
        'side' => side,
        'boundary_mm' => (y_in * MM_PER_INCH).round(2),
        'x0_mm' => (x0_in * MM_PER_INCH).round(2),
        'x1_mm' => (x1_in * MM_PER_INCH).round(2),
        'region' => region ? region['region'] : nil,
        'board_missing' => region ? Array(region['board_missing']) : nil
      }
      refs = if region
        entry = region.dig('sides', side) || {}
        {
          'boards' => Array(entry['boards']),
          'handles' => Array(entry['handles']),
          'entity_ids' => Array(entry['entity_ids'])
        }
      else
        {}
      end
      GenerationTrace.rule('structural_support_board', text || "承托板边界读结构图空间（#{side}）",
                           values: values, refs: refs)
    end

    # 用一条水平边界找回「上沿就是这条线」的空间（门板行底部 / 壁龛顶）。
    def self.graph_region_at_top(graph, y_mm, x0_mm, x1_mm, tol_mm = 1.0)
      return nil unless graph

      Array(graph['enclosure_regions']).select do |region|
        (region['y1'].to_f - y_mm).abs <= tol_mm &&
          [region['x1'].to_f, x1_mm].min - [region['x0'].to_f, x0_mm].max > tol_mm
      end.max_by do |region|
        [region['x1'].to_f, x1_mm].min - [region['x0'].to_f, x0_mm].max
      end
    end
  end
end
