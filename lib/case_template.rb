# frozen_string_literal: true

require_relative 'board_relations'

module Sulinecad
  # 列重复模板：把人工纠正案例拆成「固定框架板」+「每列重复板」。
  #
  # 例：全正面封板衣柜 = 前后饰条/左右侧板/背板/顶底结构（框架）
  #                    + 每列一块中层封板、一块顶部格子薄板（列重复）。
  # 线框从 3 门变 4 门时，框架不变，按新线框的列数复制每列板件，
  # 这样「改结构」也能复用同一份案例，而不只是「改尺寸」。
  #
  # 模板只表达稳定结构：列边界必须严格落在断点上；跨列、落点模糊的
  # 板件会让模板判定为不适用（返回 nil），回退到精确案例/基础规则，避免误生成。
  module CaseTemplate
    NEAR_MM = 0.6

    class << self
      # 从（已归一化的）板件清单与线框断点构建模板；不适用时返回 nil。
      def build(boards, breakpoints)
        return nil unless breakpoints.is_a?(Hash)
        x = Array(breakpoints['x']).map(&:to_f)
        z = Array(breakpoints['z']).map(&:to_f)
        return nil if x.length < 3 || z.length < 2

        thickness = Sulinecad::BoardRelations.analyze(boards)['thickness'].to_f
        depth = Sulinecad::BoardRelations.analyze(boards)['depth'].to_f
        # 图纸可能漏画右侧板线：先从通高框架板推断左右边框宽度，
        # 补回缺失的边框断点，否则最后一列会被当成边框、列数少一列。
        left_border, right_border = infer_borders(boards, x, z)
        x = normalize_breakpoints(x, left_border, right_border)
        return nil if x.length < 4

        bands = column_bands(x)
        return nil if bands.empty?
        # 列板边界允许一个板厚内的偏差：人工纠正时常把每列板画成等分，
        # 和 CAD 分隔线差几毫米；这类偏差不应让整份模板失效。
        column_tol = thickness > 0.01 ? thickness : 18.0

        frame = []
        boards.each do |board|
          next if bands.any? { |left, right| column_match?(board, left, right, column_tol) }
          faces = frame_expressions(board, x, z, depth, thickness)
          return nil if faces.nil?
          frame << rule(board, faces)
        end

        per_column = bands.map do |left, right|
          boards.select { |board| column_match?(board, left, right, column_tol) }
                .map { |board| rule(board, column_expressions(board, z, depth, thickness)) }
                .sort_by { |item| [item['faces']['z0'], item['faces']['y0']] }
        end
        return nil if per_column.first.nil? || per_column.first.empty?
        # 各列结构必须一致，否则无法用「单列原型」复制。
        shapes = per_column.map { |rules| column_shape(rules) }
        return nil unless shapes.uniq.length == 1

        {
          'columns' => bands.length,
          'frame' => frame,
          'column' => per_column.first,
          # 左右边框宽度：应用模板时即使新图纸漏画了侧板线，也能按宽度补回来，
          # 保证「柜类型决定结构，几何只决定尺寸和列数」。
          'left_border' => left_border.round(2),
          'right_border' => right_border.round(2),
          'source_breakpoints' => { 'x' => x, 'z' => z }
        }
      end

      # 按新线框断点展开模板，返回板件清单（mm，已归一化）。
      def boards(template, breakpoints, settings)
        x = Array(breakpoints['x']).map(&:to_f)
        z = Array(breakpoints['z']).map(&:to_f)
        x = restore_borders(template, x)
        return [] if x.length < 4 || z.length < 2

        thickness = settings['board_thickness_mm'].to_f
        depth = settings['depth_mm'].to_f
        base = base_anchors(x, z, depth, thickness)
        inner = x[1..-2]
        result = []
        id = 0
        Array(template['frame']).each do |item|
          result << evaluate_rule(item, base, thickness, id)
          id += 1
        end
        (inner.length - 1).times do |index|
          anchors = base.merge('col_left' => inner[index], 'col_right' => inner[index + 1])
          Array(template['column']).each do |item|
            result << evaluate_rule(item, anchors, thickness, id)
            id += 1
          end
        end
        result
      end

      # 按新线框断点计算列数（含边框补全）。
      def column_count(template, breakpoints)
        x = restore_borders(template, Array(breakpoints['x']).map(&:to_f))
        return 0 if x.length < 4
        x[1..-2].length - 1
      end

      private

      # 边框宽度属于柜型结构，不由图纸决定：
      # 把落在边框区内的断点统一换成模板边框。这样图纸漏画侧板线时能补回，
      # 图纸把边框画成别的宽度（例如 18 而模板是 50）时也不会多出一条假开间。
      def restore_borders(template, x)
        normalize_breakpoints(x, template['left_border'].to_f, template['right_border'].to_f)
      end

      # 用通高框架板推断左右边框宽度：贴外沿、贯穿整个高度的板件里取最宽的。
      # 例如 前饰条 0..50 通高 -> 左边框 50；右侧板 1482..1500 通高 -> 右边框 18。
      def infer_borders(boards, x, z)
        return [0.0, 0.0] if x.length < 2 || z.empty?
        outer_left = x.first
        outer_right = x.last
        full = boards.select { |board| near?(board['z0'], z.first) && near?(board['z1'], z.last) }
        left = full.select { |board| near?(board['x0'], outer_left) }
                   .map { |board| board['x1'].to_f - board['x0'].to_f }.max.to_f
        right = full.select { |board| near?(board['x1'], outer_right) }
                    .map { |board| board['x1'].to_f - board['x0'].to_f }.max.to_f
        [left, right]
      end

      def normalize_breakpoints(x, left_border, right_border)
        values = x.map(&:to_f).sort.uniq
        return values if values.length < 2

        outer_left = values.first
        outer_right = values.last
        inner = values[1..-2] || []

        if left_border > 0.01
          inner = inner.reject { |value| value <= outer_left + left_border + NEAR_MM }
          inner << outer_left + left_border
        end
        if right_border > 0.01
          inner = inner.reject { |value| value >= outer_right - right_border - NEAR_MM }
          inner << outer_right - right_border
        end
        ([outer_left] + inner + [outer_right]).sort.uniq
      end

      def column_bands(x)
        x[1..-2].each_cons(2).to_a
      end

      def base_anchors(x, z, depth, thickness)
        anchors = {
          'outer_left' => 0.0,
          'outer_right' => x.last,
          'inner_left' => x[1],
          'inner_right' => x[-2],
          'front' => 0.0,
          'back' => depth,
          'back_front' => depth - thickness,
          'width' => x.last,
          'height' => z.last,
          't' => thickness
        }
        z.each_with_index { |value, index| anchors["wz#{index}"] = value }
        anchors
      end

      def frame_expressions(board, x, z, depth, thickness)
        x0 = semantic_x(board['x0'], x, thickness)
        x1 = semantic_x(board['x1'], x, thickness)
        return nil if x0.nil? || x1.nil?
        {
          'x0' => x0, 'x1' => x1,
          'y0' => Sulinecad::BoardRelations.depth_anchor_expression(board['y0'], depth, thickness),
          'y1' => Sulinecad::BoardRelations.depth_anchor_expression(board['y1'], depth, thickness),
          'z0' => Sulinecad::BoardRelations.breakpoint_expression(board['z0'], z, 'wz', thickness),
          'z1' => Sulinecad::BoardRelations.breakpoint_expression(board['z1'], z, 'wz', thickness)
        }
      end

      def column_expressions(board, z, depth, thickness)
        {
          'x0' => 'col_left', 'x1' => 'col_right',
          'y0' => Sulinecad::BoardRelations.depth_anchor_expression(board['y0'], depth, thickness),
          'y1' => Sulinecad::BoardRelations.depth_anchor_expression(board['y1'], depth, thickness),
          'z0' => Sulinecad::BoardRelations.breakpoint_expression(board['z0'], z, 'wz', thickness),
          'z1' => Sulinecad::BoardRelations.breakpoint_expression(board['z1'], z, 'wz', thickness)
        }
      end

      # 框架板的 X 落点只允许：外左/内左/内右/外右，以及贴边少量偏移（如侧板厚度）。
      # 落在内部列边界或偏移过大时视为模板不适用。
      def semantic_x(value, x, thickness)
        candidates = {
          'outer_left' => 0.0,
          'inner_left' => x[1],
          'inner_right' => x[-2],
          'outer_right' => x.last
        }
        name, base = candidates.min_by { |_key, candidate| (candidate - value).abs }
        delta = (value - base).round(2)
        return nil if delta.abs > thickness * 2.5
        "#{name}#{Sulinecad::BoardRelations.offset_expression(delta, thickness)}"
      end

      def rule(board, faces)
        {
          'name' => board['name'].to_s,
          'material' => board['material'].to_s,
          'faces' => faces
        }
      end

      def column_shape(rules)
        rules.map do |item|
          faces = item['faces']
          [item['name'], item['material'], faces['y0'], faces['y1'], faces['z0'], faces['z1']]
        end.sort
      end

      def evaluate_rule(item, anchors, thickness, id)
        faces = item['faces'] || {}
        {
          'name' => item['name'].to_s,
          'board_id' => id,
          'material' => item['material'].to_s,
          'x0' => value_of(faces['x0'], anchors, thickness),
          'y0' => value_of(faces['y0'], anchors, thickness),
          'z0' => value_of(faces['z0'], anchors, thickness),
          'x1' => value_of(faces['x1'], anchors, thickness),
          'y1' => value_of(faces['y1'], anchors, thickness),
          'z1' => value_of(faces['z1'], anchors, thickness)
        }
      end

      def value_of(expression, anchors, thickness)
        value = Sulinecad::BoardRelations.evaluate(expression, anchors, thickness)
        value.nil? ? 0.0 : value.to_f.round(2)
      end

      def near?(value, target)
        (value.to_f - target.to_f).abs <= NEAR_MM
      end

      # 板件是否落在某一列区间内（允许 tolerance 内的画图误差）。
      def column_match?(board, left, right, tolerance)
        (board['x0'].to_f - left).abs <= tolerance &&
          (board['x1'].to_f - right).abs <= tolerance
      end
    end
  end
end
