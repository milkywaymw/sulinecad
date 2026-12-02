# frozen_string_literal: true

module Sulinecad
  # 试算对比的只读视口工具：把两次生成的结果叠加显示。
  #
  # 颜色：绿=新增，红=消失，橙=移动，灰=未变。
  # Esc 退出并清除。工具不修改模型，比较用的临时柜体已在 TrialCompare 里删除。
  class TrialCompareTool
    UNCHANGED_COLOR = [170, 170, 170].freeze
    ADDED_COLOR = [30, 170, 60].freeze
    REMOVED_COLOR = [220, 40, 40].freeze
    MOVED_COLOR = [240, 160, 20].freeze
    PANEL_COLOR = [20, 20, 20].freeze

    def initialize(result)
      @result = result
      @panel_lines = build_panel
      @groups = build_groups
    end

    def activate
      Sketchup.status_text = '试算对比：绿=新增 红=消失 橙=移动 灰=未变；Esc 退出'
      Sketchup.active_model.active_view.invalidate
    end

    def deactivate(view)
      @groups = []
      view.invalidate if view
    end

    def onCancel(_reason, view)
      @groups = []
      Sketchup.status_text = ''
      view.invalidate if view
    end

    def draw(view)
      @groups.each do |group|
        view.line_width = group[:width]
        view.drawing_color = group[:color]
        group[:segments].each { |a, b| view.draw(GL_LINES, [a, b]) }
      end
      draw_panel(view)
    end

    private

    def build_groups
      moved_from = @result[:moved].map { |item| item['from'] }
      moved_to = @result[:moved].map { |item| item['to'] }
      unchanged = @result[:current] - @result[:removed] - moved_from
      [
        { color: UNCHANGED_COLOR, width: 1, segments: segments_for(unchanged) },
        { color: ADDED_COLOR, width: 3, segments: segments_for(@result[:added]) },
        { color: REMOVED_COLOR, width: 3, segments: segments_for(@result[:removed]) },
        { color: MOVED_COLOR, width: 3, segments: segments_for(moved_to) + segments_for(moved_from) }
      ].reject { |group| group[:segments].empty? }
    end

    def segments_for(boards)
      boards.flat_map { |board| box_segments(board['bounds_mm']) }
    end

    # bounds_mm 是世界坐标 mm，SketchUp 内部单位是英寸，这里换回英寸。
    def box_segments(bounds_mm)
      values = bounds_mm.map { |value| value / Sulinecad::MM_PER_INCH }
      xs = [values[0], values[3]]
      ys = [values[1], values[4]]
      zs = [values[2], values[5]]
      corners = xs.product(ys, zs).map { |x, y, z| Geom::Point3d.new(x, y, z) }
      segments = []
      corners.each_with_index do |a, i|
        corners.each_with_index do |b, j|
          next unless j > i
          changes = [(a.x - b.x).abs > 1e-6, (a.y - b.y).abs > 1e-6,
                     (a.z - b.z).abs > 1e-6].count(true)
          segments << [a, b] if changes == 1
        end
      end
      segments
    end

    def build_panel
      lines = ["试算对比：#{@result[:param]} #{format_value(@result[:from])} → #{format_value(@result[:to])}",
               '模式：基础规则（不使用案例库）',
               "当前 #{@result[:current].length} 块 → 候选 #{@result[:candidate].length} 块；" \
               "新增 #{@result[:added].length}，消失 #{@result[:removed].length}，" \
               "移动 #{@result[:moved].length}，未变 #{@result[:unchanged]}"]
      shown = 0
      @result[:added].each do |board|
        break if shown >= 12
        lines << "+ #{board_label(board)} #{board['bounds_mm'].inspect}"
        shown += 1
      end
      @result[:removed].each do |board|
        break if shown >= 12
        lines << "- #{board_label(board)} #{board['bounds_mm'].inspect}"
        shown += 1
      end
      @result[:moved].each do |item|
        break if shown >= 12
        lines << "~ #{board_label(item['to'])} #{item['from']['bounds_mm'].inspect} → #{item['to']['bounds_mm'].inspect}"
        shown += 1
      end
      total = @result[:added].length + @result[:removed].length + @result[:moved].length
      lines << "… 其余 #{total - shown} 块变化省略" if total > shown
      lines
    end

    def board_label(board)
      name = board['name'].to_s
      name.empty? ? '(空名)' : name
    end

    def format_value(value)
      value.is_a?(Numeric) ? value.round(3).to_s : value.to_s
    end

    def draw_panel(view)
      @panel_lines.first(15).each_with_index do |line, index|
        view.draw_text(Geom::Point3d.new(20, 40 + index * 16, 0), line,
                       font_size: 12, color: PANEL_COLOR)
      end
    end
  end
end
