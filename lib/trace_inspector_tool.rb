# frozen_string_literal: true

module Sulinecad
  # 只读查看工具：点柜体板件，高亮这块板和它的参照线，并显示这次生成的依据。
  #
  # 依据来自柜体实例属性里的 GenerationTrace（生成当时写入），不是事后重算，
  # 所以移动柜体、保存重开后看到的仍是当时实际走过的规则。
  #
  # 交互：
  #   - 点板件：高亮板件 + 参照横线/侧线段，显示一句话原因、判断值、来源代码。
  #   - 点柜体本身：显示整体生成摘要（命中方式、案例匹配过程）。
  #   - Esc：清除高亮并退出。
  class TraceInspectorTool
    BOARD_COLOR = [220, 40, 40].freeze
    REF_COLOR = [30, 120, 220].freeze
    PANEL_COLOR = [20, 20, 20].freeze

    def initialize
      @board_segments = []
      @ref_segments = []
      @panel_lines = []
    end

    def activate
      reset(Sketchup.active_model.active_view)
    end

    def deactivate(view)
      reset(view)
    end

    def onCancel(_reason, view)
      reset(view)
    end

    # 点选：先找到柜体实例和板件组，再按生成记录解释并高亮。
    def onLButtonDown(_flags, x, y, view)
      model = Sketchup.active_model
      pick_helper = view.pick_helper
      pick_helper.do_pick(x, y)
      instance, board = locate(pick_helper.best_picked)
      if instance.nil?
        reset(view)
        return
      end

      trace = GenerationTrace.read(instance)
      if trace.nil?
        @board_segments = []
        @ref_segments = []
        @panel_lines = ["柜体：#{instance_label(instance)}",
                        '暂无生成记录（旧柜体或不是 Sulinecad 生成的）。']
      elsif board.nil?
        # 点中柜体本身：显示整体摘要，不高亮单块板。
        @board_segments = []
        @ref_segments = []
        @panel_lines = GenerationTrace.summary(instance).lines.map(&:chomp)
      else
        entry = match_board(trace, board)
        build_highlight(instance, board, trace, entry)
        @panel_lines = explain(instance, trace, entry).lines.map(&:chomp)
      end

      Sketchup.status_text = @panel_lines.first(2).join(' | ')
      puts @panel_lines.join("\n")
      view.invalidate
    rescue StandardError => e
      puts "TraceInspectorTool error: #{e.message}"
    end

    # 视口绘制：红=板件轮廓，蓝=参照线，左上角=精简面板。
    def draw(view)
      unless @ref_segments.empty?
        view.line_width = 2
        view.drawing_color = REF_COLOR
        @ref_segments.each { |a, b| view.draw(GL_LINES, [a, b]) }
      end
      unless @board_segments.empty?
        view.line_width = 3
        view.drawing_color = BOARD_COLOR
        @board_segments.each { |a, b| view.draw(GL_LINES, [a, b]) }
      end
      draw_panel(view) unless @panel_lines.empty?
    end

    private

    def reset(view = nil)
      @board_segments = []
      @ref_segments = []
      @panel_lines = []
      Sketchup.status_text = '点选柜体板件查看生成依据；点柜体看整体；Esc 清除并退出'
      view.invalidate if view
    end

    # 从拾取结果向上找：板件组 -> 所属 ComponentDefinition -> 柜体实例。
    # 直接点中柜体实例时返回 [instance, nil]。
    def locate(entity)
      return [nil, nil] unless entity

      # 直接点中柜体实例（板件是 Group，不是 ComponentInstance）。
      if entity.is_a?(Sketchup::ComponentInstance) && !entity.is_a?(Sketchup::Group)
        return [entity, nil]
      end

      board = board_group_for(entity)
      return [nil, nil] unless board

      definition = board.parent
      return [nil, nil] unless definition.is_a?(Sketchup::ComponentDefinition)

      instance = definition.instances.find { |inst| GenerationTrace.read(inst) } ||
                 definition.instances.first
      return [nil, nil] unless instance

      [instance, board]
    end

    # 面/边 -> 所属 ComponentDefinition -> 该定义的实例（板件组）。
    def board_group_for(entity)
      return entity if entity.is_a?(Sketchup::Group)

      node = entity
      6.times do
        return nil if node.nil?
        return node if node.is_a?(Sketchup::Group)

        if node.is_a?(Sketchup::ComponentDefinition)
          inst = node.instances.first
          return inst.is_a?(Sketchup::Group) ? inst : nil
        end

        node = node.respond_to?(:parent) ? node.parent : nil
      end
      nil
    end

    # 用板件当前 bounds（换算成 mm）在生成记录里找回对应条目。
    def match_board(trace, group)
      bounds = mm_bounds(group)
      Array(trace['boards']).find do |board|
        values = Array(board['bounds_mm']).map(&:to_f)
        next false unless values.length == 6
        values.each_with_index.all? { |value, index| (value - bounds[index]).abs <= 0.05 }
      end
    end

    def mm_bounds(group)
      bounds = group.bounds
      [bounds.min.x, bounds.min.y, bounds.min.z,
       bounds.max.x, bounds.max.y, bounds.max.z].map do |value|
        (value * Sulinecad::MM_PER_INCH).round(2)
      end
    end

    # 板件轮廓 + 规则引用的横线/侧线段，全部按实例变换换到世界坐标。
    def build_highlight(instance, group, trace, entry)
      @board_segments = box_segments(instance, group.bounds)
      @ref_segments = []
      return unless entry

      index = Array(trace['boards']).index(entry)
      rule = Array(trace['rules']).find do |item|
        Array(item['board_indices']).include?(index)
      end
      return unless rule

      refs = rule['refs'] || {}
      definition_bounds = instance.definition.bounds
      Array(refs['split_lines_mm']).each do |y_mm|
        @ref_segments.concat(horizontal_segment(instance, definition_bounds, y_mm.to_f))
      end
      if refs['top_bottom_mm']
        @ref_segments.concat(horizontal_segment(instance, definition_bounds, refs['top_bottom_mm'].to_f))
      end
      side = rule.dig('values', 'side')
      x = side == 'right' ? definition_bounds.max.x : definition_bounds.min.x
      Array(refs['side_segments_mm']).each do |from_mm, to_mm|
        @ref_segments << [world_point(instance, x, from_mm.to_f, definition_bounds.min.z),
                          world_point(instance, x, to_mm.to_f, definition_bounds.min.z)]
      end
    end

    def box_segments(instance, bounds)
      xs = [bounds.min.x, bounds.max.x]
      ys = [bounds.min.y, bounds.max.y]
      zs = [bounds.min.z, bounds.max.z]
      corners = xs.product(ys, zs).map { |x, y, z| Geom::Point3d.new(x, y, z) }
      segments = []
      corners.each_with_index do |a, i|
        corners.each_with_index do |b, j|
          next unless j > i
          changes = [(a.x - b.x).abs > 1e-6, (a.y - b.y).abs > 1e-6, (a.z - b.z).abs > 1e-6].count(true)
          segments << [a, b] if changes == 1
        end
      end
      segments.map { |a, b| [instance.transformation * a, instance.transformation * b] }
    end

    # 在柜体前表面画一条横线：局部 x 为宽度，y 为高度，z 为深度。
    def horizontal_segment(instance, bounds, y_mm)
      y = y_mm / Sulinecad::MM_PER_INCH
      z = bounds.min.z
      [[world_point(instance, bounds.min.x, y_mm, z),
        world_point(instance, bounds.max.x, y_mm, z)]]
    end

    def world_point(instance, x, y_mm, z)
      instance.transformation * Geom::Point3d.new(x, y_mm / Sulinecad::MM_PER_INCH, z)
    end

    # 一句话解释：优先用规则记录，没有规则时回退到代码来源。
    def explain(instance, trace, entry)
      context = trace['context'] || {}
      lines = ["柜体：#{instance_label(instance)}  方式：#{method_text(context)}"]
      return lines.join("\n") unless entry

      board_name = entry['name'].to_s.empty? ? '(空名板)' : entry['name']
      lines << "板件：#{board_name}  #{entry['bounds_mm'].inspect} mm"
      lines << "来源：#{entry['source']}"

      index = Array(trace['boards']).index(entry)
      rule = Array(trace['rules']).find do |item|
        Array(item['board_indices']).include?(index)
      end
      if rule
        lines << "原因：#{rule['text']}"
        lines << "判断值：#{rule['values'].inspect}"
        lines << "参照：#{rule['refs'].inspect}"
      else
        lines << "原因：该板由 #{entry['source']} 生成，这个分支还没有一句话解释。"
      end
      lines << "案例：#{case_text(context)}"
      lines.join("\n")
    end

    def method_text(context)
      if context['method'] == 'case'
        "案例 #{context['case_id']}（#{context['matched_by'] || 'signature'}）"
      else
        '基础规则'
      end
    end

    def case_text(context)
      match = context['case_match']
      return '无匹配记录' unless match.is_a?(Hash)

      attempts = Array(match['attempts'])
      hit = attempts.find { |attempt| attempt['reason'] == 'hit' }
      return "命中 #{hit['stage']} id=#{hit['case_id']}" if hit

      rejects = attempts.reject { |attempt| attempt['reason'] == 'hit' }
      return '未命中，已用基础规则' if rejects.empty?

      last = rejects.last
      "未命中：最后拒绝 #{last['stage']} #{last['source_name']}（#{last['reason']}）"
    end

    def instance_label(instance)
      name = instance.name.to_s
      name.empty? ? instance.definition.name.to_s : name
    end

    def draw_panel(view)
      lines = @panel_lines.first(8)
      lines.each_with_index do |line, index|
        view.draw_text(Geom::Point3d.new(20, 40 + index * 16, 0), line,
                       font_size: 12, color: PANEL_COLOR)
      end
    end
  end
end
