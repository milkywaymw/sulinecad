# frozen_string_literal: true

module Sulinecad
  # 板件关系引擎：把"绝对坐标板件清单"升级为"关系驱动板件清单"。
  #
  # 每个板件的六个面（x0/x1/y0/y1/z0/z1）可绑定一个表达式：
  #   fixed(268)       固定尺寸（默认，保持原样）
  #   left_inner       贴齐锚点（锚点由 width/depth/thickness 等参数计算）
  #   right_inner - 1t 贴齐后偏移一个板厚（t = thickness）
  #   back_front + 6   贴齐后偏移 6mm
  #
  # 参数变化时重新计算锚点并求各面坐标，实现"横板夹在两侧板之间"这类
  # 工艺关系，而不是死记某一张图纸的尺寸。禁用板件可让某块板不再生成。
  module BoardRelations
    FACES = %w[x0 x1 y0 y1 z0 z1].freeze
    DEFAULT_THICKNESS = 18.0

    class << self
      # 从（已归一化的）板件清单推断参数与默认关系。
      # 默认所有面都用 fixed(原值)，因此应用后与原始清单完全一致（向后兼容）。
      def default_relations(boards)
        params = analyze(boards)
        {
          'params' => params,
          'boards' => boards.each_with_index.map do |board, index|
            {
              'index' => index,
              # 稳定 ID 与生成端一致；删板或禁用后仍能对上同一块板。
              'board_id' => (board['board_id'] || index).to_i,
              'name' => board['name'].to_s,
              'disabled' => false,
              'faces' => FACES.each_with_object({}) do |face, faces|
                faces[face] = "fixed(#{board[face]})"
              end
            }
          end
        }
      end

      # 保存案例时把绝对坐标推断成锚点表达式：
      #   x 面 -> wx{i}（源线框 X 断点）± 偏移
      #   z 面 -> wz{i}（源线框高度断点）± 偏移
      #   y 面 -> front / back / back_front ± 偏移
      # 这样同一柜型换尺寸后，生成时按新线框断点重算，不必重新纠正。
      def infer_relations(boards, x_breakpoints = nil, z_breakpoints = nil)
        params = analyze(boards)
        params['x_breakpoints'] = Array(x_breakpoints).map(&:to_f)
        params['z_breakpoints'] = Array(z_breakpoints).map(&:to_f)
        {
          'params' => params,
          'boards' => boards.each_with_index.map do |board, index|
            {
              'index' => index,
              'board_id' => (board['board_id'] || index).to_i,
              'name' => board['name'].to_s,
              'disabled' => false,
              'faces' => FACES.each_with_object({}) do |face, faces|
                faces[face] = expression_for_face(board, face, params)
              end
            }
          end
        }
      end

      # 关系里是否已经用上了断点锚点（wx/wz）。旧案例全为 fixed，需要升级。
      def parametric?(relations)
        return false unless relations.is_a?(Hash)
        Array(relations['boards']).any? do |rule|
          (rule['faces'] || {}).values.any? { |expression| expression.to_s.match?(/\Aw[ xz]\d/) }
        end
      end

      # 供模板模块复用的表达式工具（保持私有实现不变）。
      def breakpoint_expression(value, breakpoints, prefix, thickness = DEFAULT_THICKNESS)
        axis_expression(value, breakpoints, prefix, thickness)
      end

      def depth_anchor_expression(value, depth, thickness = DEFAULT_THICKNESS)
        depth_expression(value, depth, thickness)
      end

      def offset_expression(delta, thickness = DEFAULT_THICKNESS)
        offset_suffix(delta, thickness)
      end

      # 从板件清单推断参数：外框宽/深/高、板厚、侧板宽、底板/顶板高度。
      def analyze(boards)
        return default_params if boards.empty?
        xs0 = boards.map { |board| board['x0'].to_f }
        xs1 = boards.map { |board| board['x1'].to_f }
        ys0 = boards.map { |board| board['y0'].to_f }
        ys1 = boards.map { |board| board['y1'].to_f }
        zs0 = boards.map { |board| board['z0'].to_f }
        zs1 = boards.map { |board| board['z1'].to_f }
        thickness = common_thickness(boards)
        bottom_board = boards.find { |board| board['name'].to_s.include?('底板') }
        top_board = boards.find { |board| board['name'].to_s.match?(/横向板|顶板/) }
        {
          'width' => (xs1.max - xs0.min).round(2),
          'depth' => (ys1.max - ys0.min).round(2),
          'height' => (zs1.max - zs0.min).round(2),
          'thickness' => thickness,
          'left_side' => side_width(boards, '左侧板', thickness),
          'right_side' => side_width(boards, '右侧板', thickness),
          'bottom_z' => (bottom_board ? bottom_board['z0'].to_f : thickness).round(2),
          'top_underside' => (top_board ? top_board['z0'].to_f : zs1.max - thickness).round(2)
        }
      end

      # 参数 -> 锚点数值表。锚点名可被关系表达式直接引用。
      # base_boards 存在时，额外注入 b{i}_{face} 锚点（引用第 i 块板的某个面），
      # 用于"贴齐某块板的前面"这类从模型点选生成的关系。
      # x_breakpoints / z_breakpoints 存在时，注入 wx{i} / wz{i} 断点锚点，
      # 让案例板件跟着源线框的断点位置走，实现同柜型跨尺寸复用。
      def anchors_for(params, base_boards = nil)
        thickness = params['thickness'].to_f
        width = params['width'].to_f
        depth = params['depth'].to_f
        height = params['height'].to_f
        anchors = {
          'left' => 0.0,
          'right' => width,
          'width' => width,
          'front' => 0.0,
          'back' => depth,
          'left_inner' => params['left_side'].to_f,
          'right_inner' => width - params['right_side'].to_f,
          'back_front' => depth - thickness,
          'floor' => 0.0,
          'top' => height,
          'height' => height,
          'bottom_top' => params['bottom_z'].to_f + thickness,
          'top_underside' => params['top_underside'].to_f,
          't' => thickness
        }
        Array(params['x_breakpoints']).each_with_index do |value, index|
          anchors["wx#{index}"] = value.to_f
        end
        Array(params['z_breakpoints']).each_with_index do |value, index|
          anchors["wz#{index}"] = value.to_f
        end
        if base_boards
          base_boards.each_with_index do |board, index|
            # 稳定 ID 优先：禁用板件后剩余板件仍用案例原始编号。
            key = board['board_id'] || index
            FACES.each do |face|
              anchors["b#{key}_#{face}"] = board[face].to_f
            end
          end
        end
        anchors
      end

      # 求值单个面表达式；无法解析时返回 nil（调用方保留原值）。
      def evaluate(expression, anchors, thickness)
        text = expression.to_s.strip
        return nil if text.empty?
        fixed = text.match(/\Afixed\(([-+]?\d+(?:\.\d+)?)\)\z/)
        return fixed[1].to_f if fixed
        parts = text.match(/\A([a-z_][a-z0-9_]*)(?:\s*([+-])\s*(\d+(?:\.\d+)?)(t|mm)?)?\z/)
        return nil unless parts
        base = anchors[parts[1]]
        return nil if base.nil?
        return base unless parts[2]
        delta = parts[3].to_f
        delta *= thickness if parts[4] == 't'
        parts[2] == '+' ? base + delta : base - delta
      end

      # 按关系与参数重算板件清单：禁用的板件被移除，绑定表达式的面被覆盖。
      def apply(boards, relations, overrides = {})
        return boards if relations.nil?
        params = (relations['params'] || {}).merge(overrides || {})
        anchors = anchors_for(params, boards)
        thickness = params['thickness'].to_f
        (relations['boards'] || []).each_with_object([]) do |rule, result|
          next if rule['disabled']
          board = find_board(boards, rule)
          next unless board
          updated = board.dup
          (rule['faces'] || {}).each do |face, expression|
            next unless FACES.include?(face)
            value = evaluate(expression, anchors, thickness)
            updated[face] = value.round(2) unless value.nil?
          end
          result << updated
        end
      end

      private

      # 优先按稳定 ID 找板件；旧关系没有 board_id 时回退数组索引。
      def find_board(boards, rule)
        if rule['board_id']
          found = boards.find do |board|
            !board['board_id'].nil? && board['board_id'].to_i == rule['board_id'].to_i
          end
          return found if found
        end
        boards[rule['index'].to_i]
      end

      def expression_for_face(board, face, params)
        value = board[face].to_f
        thickness = params['thickness'].to_f
        case face
        when 'x0', 'x1'
          axis_expression(value, params['x_breakpoints'], 'wx', thickness)
        when 'z0', 'z1'
          axis_expression(value, params['z_breakpoints'], 'wz', thickness)
        else
          depth_expression(value, params['depth'].to_f, thickness)
        end
      end

      # 找最近的断点，用「断点锚点 + 偏移」表示；偏移尽量写成板厚倍数（1t）。
      def axis_expression(value, breakpoints, prefix, thickness)
        list = Array(breakpoints).map(&:to_f)
        return "fixed(#{format_mm(value)})" if list.empty?
        base, index = list.each_with_index.min_by { |candidate, _i| (candidate - value).abs }
        delta = (value - base).round(2)
        "#{prefix}#{index}#{offset_suffix(delta, thickness)}"
      end

      # 深度方向（y）没有线框断点：用前/后/背板前三个语义锚点表示。
      def depth_expression(value, depth, thickness)
        candidates = { 'front' => 0.0, 'back' => depth, 'back_front' => depth - thickness }
        name, base = candidates.min_by { |_key, candidate| (candidate - value).abs }
        delta = (value - base).round(2)
        "#{name}#{offset_suffix(delta, thickness)}"
      end

      def offset_suffix(delta, thickness)
        # 0.05mm 内的误差来自签名取整（0.001 inch），直接吸附到断点，不写成偏移。
        return '' if delta.abs < 0.05
        sign = delta.positive? ? '+' : '-'
        magnitude = delta.abs
        if thickness.to_f.positive?
          multiple = (magnitude / thickness).round
          if multiple >= 1 && (magnitude - multiple * thickness).abs < 0.05
            return "#{sign}#{multiple}t"
          end
        end
        "#{sign}#{format_mm(magnitude)}"
      end

      def format_mm(value)
        format('%.2f', value).sub(/0+\z/, '').sub(/\.\z/, '')
      end

      def default_params
        {
          'width' => 0.0, 'depth' => 0.0, 'height' => 0.0,
          'thickness' => DEFAULT_THICKNESS, 'left_side' => DEFAULT_THICKNESS,
          'right_side' => DEFAULT_THICKNESS, 'bottom_z' => 0.0, 'top_underside' => 0.0
        }
      end

      def common_thickness(boards)
        dimensions = boards.flat_map do |board|
          [(board['x1'].to_f - board['x0'].to_f),
           (board['y1'].to_f - board['y0'].to_f),
           (board['z1'].to_f - board['z0'].to_f)]
        end.select { |value| value > 1.0 }
        return DEFAULT_THICKNESS if dimensions.empty?
        grouped = dimensions.group_by { |value| value.round(1) }
        grouped.max_by { |_value, items| items.length }&.first || DEFAULT_THICKNESS
      end

      def side_width(boards, name, default)
        board = boards.find { |item| item['name'].to_s == name }
        board ? (board['x1'].to_f - board['x0'].to_f).round(2) : default
      end
    end
  end
end
