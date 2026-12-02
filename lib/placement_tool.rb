# frozen_string_literal: true

module Sulinecad
  # 鼠标放置工具：把导入的 CAD 线框跟随光标预览，左键点击落位。
  # 预览只用 view.draw 绘制，不在模型里生成临时实体，避免推断吸附到自己。
  # 注意 InputPoint#transformation 在空白处返回单位矩阵，必须用 position 构造平移。
  class PlacementTool
    PREVIEW_COLOR = [255, 0, 255].freeze

    def initialize(model, definition, on_placed: nil)
      @model = model
      @definition = definition
      @on_placed = on_placed
      @input_point = Sketchup::InputPoint.new
      @segments = collect_segments(definition.entities, Geom::Transformation.new)
    end

    def activate
      Sketchup.set_status_text('点击放置线框，落位后输入柜体深度。')
    end

    def deactivate(view)
      Sketchup.set_status_text('')
      view.invalidate
    end

    # 深度改为落位后弹窗输入，移动过程中不再接收键盘数字。
    # 显式保留空实现，避免热重载后旧的键入逻辑残留在类里。
    def onKeyDown(_key, _repeat, _flags, _view); end

    def transformation
      if @input_point.valid?
        Geom::Transformation.new(@input_point.position)
      else
        Geom::Transformation.new
      end
    end

    def onMouseMove(_flags, x, y, view)
      @input_point.pick(view, x, y)
      view.invalidate
    end

    def draw(view)
      return if @segments.empty?

      matrix = transformation
      points = []
      @segments.each do |start_point, end_point|
        points << (matrix * start_point)
        points << (matrix * end_point)
      end
      view.drawing_color = Sketchup::Color.new(*PREVIEW_COLOR)
      view.line_width = 2
      view.draw(GL_LINES, points)
    end

    # 让 SketchUp 把预览纳入裁剪范围，否则线框靠近相机时会被裁掉。
    def getExtents
      matrix = transformation
      bounds = Geom::BoundingBox.new
      @segments.each do |start_point, end_point|
        bounds.add(matrix * start_point)
        bounds.add(matrix * end_point)
      end
      bounds
    end

    def onLButtonDown(_flags, x, y, view)
      @input_point.pick(view, x, y)
      matrix = transformation
      @model.start_operation('Sulinecad 放置 CAD 线框', true)
      instance = @model.active_entities.add_instance(@definition, matrix)
      @model.commit_operation
      @model.selection.clear
      @model.selection.add(instance)
      DebugLog.log("PlacementTool: placed #{@definition.name} at " \
                   "#{matrix.origin.to_a.map { |value| (value * 25.4).round(1) }.inspect} mm")
      callback = @on_placed
      @on_placed = nil
      @model.select_tool(nil)
      # 放置完成后的后续动作（例如自动转柜体）延后一帧执行，避免在工具回调里重入。
      # 深度不再在移动过程中输入，改由回调在落位后弹窗询问。
      if callback
        UI.start_timer(0.1, false) do
          begin
            callback.call(instance)
          rescue StandardError => e
            puts "Sulinecad placement callback failed: #{e.message}"
            DebugLog.log("PlacementTool callback failed: #{e.message}")
          end
        end
      end
      instance
    end

    def onCancel(_reason, _view)
      @model.select_tool(nil)
    end

    private

    # 递归收集定义内的 3D 边线（含嵌套组件），供预览绘制。
    def collect_segments(entities, matrix, out = [])
      entities.each do |entity|
        case entity
        when Sketchup::Edge
          out << [matrix * entity.start.position, matrix * entity.end.position]
        when Sketchup::ComponentInstance
          collect_segments(entity.definition.entities, matrix * entity.transformation, out)
        when Sketchup::Group
          collect_segments(entity.entities, matrix * entity.transformation, out)
        end
      end
      out
    end
  end
end
