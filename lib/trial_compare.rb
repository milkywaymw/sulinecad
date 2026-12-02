# frozen_string_literal: true

module Sulinecad
  # 试算对比：同一份线框按当前参数和候选参数各生成一次，比较板件变化。
  #
  # 只读：两次生成都在临时实例上完成，比较后立即删除，不写入模型。
  # 比较结果交给 TrialCompareTool 在视口叠加显示：
  #   绿=新增，红=消失，橙=移动，灰=未变。
  module TrialCompare
    MOVE_LIMIT_MM = 500.0
    SETTING_PARAMS = %w[depth_mm board_thickness_mm min_dimension_mm min_area_m2].freeze
    THRESHOLD_PARAMS = %w[wide_ratio full_ratio].freeze

    class << self
      # 菜单入口：选中源线框，输入参数和新值，启动只读对比工具。
      def run_interactive
        model = Sketchup.active_model
        return UI.messagebox('请先打开一个 SketchUp 模型。') if model.nil?

        source = selected_source(model)
        return UI.messagebox('请先选中一个源线框（DWG 组件）。') if source.nil?

        collected = Sulinecad.collect_cad_segments(model)
        segments = collected[:segments]
        return UI.messagebox('未找到线框线段。') if segments.empty?

        settings = Settings.load
        default_param = 'depth_mm'
        default_value = (settings['depth_mm'].to_f + 50).to_s
        input = UI.inputbox(
          ['参数（depth_mm / board_thickness_mm / wide_ratio / full_ratio）', '新值'],
          [default_param, default_value],
          '试算对比（只读，不保存模型）'
        )
        return unless input

        param = input[0].to_s.strip
        value = input[1].to_s.strip
        result = compare(segments, param, value)
        if result[:error]
          UI.messagebox(result[:error])
          return
        end

        model.select_tool(TrialCompareTool.new(result))
      end

      # 执行两次生成并比较。返回 { param:, from:, to:, current:, candidate:,
      # added:, removed:, moved:, unchanged: } 或 { error: }。
      def compare(segments, param, value)
        param = param.to_s.strip
        unless SETTING_PARAMS.include?(param) || THRESHOLD_PARAMS.include?(param)
          return { error: "无法识别参数 #{param}。可用：#{SETTING_PARAMS.join(' / ')} / #{THRESHOLD_PARAMS.join(' / ')}" }
        end

        candidate_value = cast_value(value)
        return { error: "无法识别数值 #{value}。" } if candidate_value.nil?

        settings = Settings.load
        current_settings = settings.merge('use_cases' => false)
        candidate_settings = current_settings.merge(param => candidate_value)

        current_boards = generate_boards(segments, current_settings, {})
        candidate_boards = if THRESHOLD_PARAMS.include?(param)
                             generate_boards(segments, candidate_settings, { param => candidate_value })
                           else
                             generate_boards(segments, candidate_settings, {})
                           end
        return { error: '当前参数生成失败。' } if current_boards.nil?
        return { error: '候选参数生成失败。' } if candidate_boards.nil?

        diff = diff_boards(current_boards, candidate_boards)
        {
          param: param,
          from: current_value(settings, param),
          to: candidate_value,
          current: current_boards,
          candidate: candidate_boards,
          added: diff[:added],
          removed: diff[:removed],
          moved: diff[:moved],
          unchanged: current_boards.length - diff[:removed].length - diff[:moved].length
        }
      end

      def cast_value(value)
        number = Float(value)
        number.finite? ? number : nil
      rescue StandardError
        nil
      end

      def current_value(settings, param)
        if THRESHOLD_PARAMS.include?(param)
          ThresholdLearner.get(param)
        else
          settings[param]
        end
      end

      # 生成一次并读出板件世界坐标；无论成功失败都删除临时实例和定义。
      def generate_boards(segments, settings, threshold_override)
        ThresholdLearner.with_override(threshold_override) do
          result = Sulinecad.generate(segments, settings)
          instances = Array(result[:instances])
          return nil if instances.empty?

          boards = instances.flat_map { |instance| boards_of(instance) }
          definitions = instances.map(&:definition).uniq
          instances.each { |instance| instance.erase! rescue nil }
          definitions.each do |definition|
            definition.erase! if definition.valid? && definition.instances.empty? rescue nil
          end
          boards
        end
      end

      def boards_of(instance)
        transform = instance.transformation
        instance.definition.entities.grep(Sketchup::Group).map do |group|
          bounds = group.bounds
          world = world_bounds(transform, bounds)
          {
            'name' => group.name.to_s,
            'bounds_mm' => world.map { |value| (value * Sulinecad::MM_PER_INCH).round(2) },
            'center' => center(world)
          }
        end
      end

      # 8 个角点变换到世界坐标后取 min/max（单位：英寸）。
      def world_bounds(transform, bounds)
        xs = [bounds.min.x, bounds.max.x]
        ys = [bounds.min.y, bounds.max.y]
        zs = [bounds.min.z, bounds.max.z]
        points = xs.product(ys, zs).map { |x, y, z| transform * Geom::Point3d.new(x, y, z) }
        [points.map(&:x).min, points.map(&:y).min, points.map(&:z).min,
         points.map(&:x).max, points.map(&:y).max, points.map(&:z).max]
      end

      def center(bounds)
        [(bounds[0] + bounds[3]) / 2.0,
         (bounds[1] + bounds[4]) / 2.0,
         (bounds[2] + bounds[5]) / 2.0]
      end

      # 按「同名 + 最近中心」配对：同名且移动不超过阈值的算同一块板。
      def diff_boards(current, candidate)
        remaining = current.dup
        added = []
        moved = []
        candidate.each do |candidate_board|
          pool = remaining.select { |board| board['name'] == candidate_board['name'] }
          match = pool.min_by { |board| center_distance(board, candidate_board) }
          if match && center_distance(match, candidate_board) <= MOVE_LIMIT_MM
            remaining.delete(match)
            if bounds_differ?(match, candidate_board)
              moved << { 'name' => candidate_board['name'], 'from' => match, 'to' => candidate_board }
            end
          else
            added << candidate_board
          end
        end
        { added: added, removed: remaining, moved: moved }
      end

      def center_distance(a, b)
        dx = a['center'][0] - b['center'][0]
        dy = a['center'][1] - b['center'][1]
        dz = a['center'][2] - b['center'][2]
        Math.sqrt(dx * dx + dy * dy + dz * dz) * Sulinecad::MM_PER_INCH
      end

      def bounds_differ?(a, b)
        a['bounds_mm'].each_with_index.any? do |value, index|
          (value - b['bounds_mm'][index]).abs > 0.05
        end
      end

      def selected_source(model)
        selection = model.selection
        chosen = selection.to_a.find { |entity| CadSource.source?(entity) }
        chosen ||= selection.first if selection.length == 1
        chosen.is_a?(Sketchup::ComponentInstance) ? chosen : nil
      end
    end
  end
end
