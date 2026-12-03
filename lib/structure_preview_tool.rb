# frozen_string_literal: true

require_relative 'structural_analyzer'

module Sulinecad
  # 结构分析预览：在 SketchUp 视口里只读显示 StructuralAnalyzer 的理解结果。
  #
  # 颜色：蓝=板件，橙=拼接缝，白=正面区域，绿=开放空间，红=有歧义的板。
  # 工具不修改模型；Esc 退出即恢复。用于「生成三维之前先看算法理解了什么」。
  class StructurePreviewTool
    BOARD_COLOR = [30, 120, 220].freeze
    JOINT_COLOR = [240, 160, 20].freeze
    FACADE_COLOR = [210, 210, 210].freeze
    OPENING_COLOR = [30, 170, 60].freeze
    UNCERTAIN_COLOR = [220, 40, 40].freeze
    PANEL_COLOR = [20, 20, 20].freeze

    def initialize(report, world)
      @report = report
      @world = world
      @groups = build_groups
      @panel_lines = build_panel
    end

    def activate
      Sketchup.status_text = '结构预览：蓝=板件 橙=拼接 白=正面 绿=开放 红=歧义；Esc 退出'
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
      [
        { color: FACADE_COLOR, width: 1, segments: rects(@report['facades']) },
        { color: OPENING_COLOR, width: 2, segments: rects(@report['openings']) },
        { color: BOARD_COLOR, width: 3, segments: rects(@report['boards']) },
        { color: UNCERTAIN_COLOR, width: 3, segments: uncertain_rects },
        { color: JOINT_COLOR, width: 3, segments: joint_segments }
      ].reject { |group| group[:segments].empty? }
    end

    def rects(items)
      Array(items).flat_map { |item| rect(item['x0'], item['x1'], item['y0'], item['y1']) }
    end

    def uncertain_rects
      ids = Array(@report['uncertainties']).select { |u| u['kind'] == 'board_role' }
                                           .map { |u| u['board'] }
      rects(Array(@report['boards']).select { |b| ids.include?(b['id']) })
    end

    def joint_segments
      Array(@report['assemblies']).flat_map do |assembly|
        Array(assembly['joints']).map do |joint|
          if joint['axis'] == 'y'
            [point(joint['x0'], joint['position']), point(joint['x1'], joint['position'])]
          else
            [point(joint['position'], joint['y0']), point(joint['position'], joint['y1'])]
          end
        end
      end
    end

    def rect(x0, x1, y0, y1)
      a = point(x0, y0)
      b = point(x1, y0)
      c = point(x1, y1)
      d = point(x0, y1)
      [[a, b], [b, c], [c, d], [d, a]]
    end

    # 报告坐标是相对线框左下角的毫米；world 提供左下角的世界坐标与所在 Z 平面。
    def point(x_mm, y_mm)
      mm = Sulinecad::MM_PER_INCH
      Geom::Point3d.new(@world[:origin_x] + x_mm.to_f / mm,
                        @world[:origin_y] + y_mm.to_f / mm,
                        @world[:z])
    end

    def build_panel
      counts = @report['counts'] || {}
      lines = []
      lines << "结构预览：线段 #{counts['segments']}  闭合面 #{counts['faces']}"
      lines << "板件 #{counts['boards']}（层板 #{counts['shelves']} / 顶板 #{counts['tops']} / " \
               "侧板分段 #{counts['side_parts']} / 连续板 #{counts['continuous_panels'].to_i}）"
      lines << "拼接 #{counts['assemblies']} 处 / 缝 #{counts['joints']} 条；" \
               "正面 #{counts['facades']}（门扇 #{counts['doors'].to_i}）  开放 #{counts['openings']}  " \
               "歧义 #{Array(@report['uncertainties']).length}"
      Array(@report['boards']).first(10).each do |board|
        lines << format('  %-3s %-9s %7.1f × %-7.1f', board['id'], board['kind'],
                        board['width'], board['height'])
      end
      Array(@report['assemblies']).each do |assembly|
        joints = Array(assembly['joints']).map { |j| "#{j['axis']}=#{j['position']}" }.join(', ')
        lines << "  拼接 #{assembly['role']}: #{Array(assembly['parts']).join(' + ')} @ #{joints}"
      end
      lines
    end

    def draw_panel(view)
      @panel_lines.first(16).each_with_index do |line, index|
        view.draw_text(Geom::Point3d.new(20, 40 + index * 16, 0), line,
                       font_size: 12, color: PANEL_COLOR)
      end
    end
  end

  # 预览入口：收集线框 → 结构分析 → 只读视口。
  module StructurePreview
    class << self
      # 只做分析，不激活工具（便于控制台 / 测试调用）。
      # 返回 { report:, world:, message: }。
      def analyze(model = Sketchup.active_model)
        return { report: nil, world: nil, message: '请先打开一个 SketchUp 模型。' } if model.nil?

        source = Sulinecad.collect_cad_segments(model)
        segments = source[:segments]
        if segments.empty?
          return { report: nil, world: nil, message: '未找到线框：请选中 CAD 线框组件，或先粘贴。' }
        end

        mm = Sulinecad::MM_PER_INCH
        layers = source[:layers] || []
        ids = source[:entity_ids] || []
        segments_mm = segments.each_with_index.map do |(a, b), index|
          { x1: a[0] * mm, y1: a[1] * mm,
            x2: b[0] * mm, y2: b[1] * mm,
            layer: layers[index], entity_id: ids[index] }
        end
        report = StructuralAnalyzer.analyze(segments_mm)
        xs = segments.flat_map { |a, b| [a[0], b[0]] }
        ys = segments.flat_map { |a, b| [a[1], b[1]] }
        # collect_cad_segments 的线段是源组件局部坐标，origin 是它的世界插入点。
        origin = source[:origin] || [0.0, 0.0, 0.0]
        world = {
          origin_x: origin[0].to_f + xs.min,
          origin_y: origin[1].to_f + ys.min,
          z: plane_z(model)
        }
        { report: report, world: world, message: StructuralAnalyzer.summary(report) }
      end

      def run(model = Sketchup.active_model)
        result = analyze(model)
        if result[:report].nil?
          UI.messagebox(result[:message])
          return nil
        end
        if result[:report]['counts']['faces'].to_i.zero?
          UI.messagebox('线框没有形成闭合面，无法做结构预览。')
          return nil
        end

        model.select_tool(StructurePreviewTool.new(result[:report], result[:world]))
        result[:report]
      end

      def clear(model = Sketchup.active_model)
        model.select_tool(nil) if model
      end

      private

      # 线框所在平面：优先取选中对象的 Z，其次 0。
      def plane_z(model)
        entity = model.selection.to_a.find { |item| item.respond_to?(:bounds) && item.bounds }
        return entity.bounds.min.z if entity

        0.0
      end
    end
  end
end
