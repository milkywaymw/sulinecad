# frozen_string_literal: true

module Sulinecad
  # 在模型里点选板件的某个面，生成 b{i}_{face} 关系锚点表达式。
  # 方向由面的法线判断：±X -> x0/x1，±Y -> y0/y1，±Z -> z0/z1。
  class PickFaceTool
    MM_PER_INCH = 25.4
    MATCH_TOL_MM = 0.6

    def initialize(boards, on_pick, on_cancel, cabinet = nil)
      @boards = boards
      @on_pick = on_pick
      @on_cancel = on_cancel
      @cabinet = cabinet
      @picked = false
    end

    def activate
      Sketchup.set_status_text('点选要参考的板件面（按 Esc 取消）')
    end

    def deactivate(view)
      Sketchup.set_status_text('')
      view.invalidate
      @on_cancel.call unless @picked
    end

    def onMouseMove(_flags, x, y, view)
      face = picked_face(view, x, y)
      if face != @hover
        @hover = face
        view.invalidate
      end
    end

    def onLButtonUp(_flags, x, y, view)
      face = picked_face(view, x, y)
      return unless face
      expression = expression_for(face)
      if expression
        @picked = true
        @on_pick.call(expression)
      else
        UI.messagebox('无法识别该面属于案例中的板件。')
      end
      Sketchup.active_model.select_tool(nil)
    end

    def onKeyDown(key, _repeat, _flags, _view)
      Sketchup.active_model.select_tool(nil) if key == 27
    end

    def draw(view)
      return unless @hover && @hover.valid?
      view.drawing_color = Sketchup::Color.new(255, 200, 0, 120)
      view.draw(GL_POLYGON, @hover.vertices.map(&:position))
    end

    private

    # PickHelper 官方入口是 do_pick + picked_face；面嵌套在组件/Group 内时
    # picked_face 可能为空，需从拾取路径用 leaf_at 取最深的 face。
    def picked_face(view, x, y)
      helper = view.pick_helper
      helper.do_pick(x, y)
      candidates = []
      top = helper.picked_face
      candidates << top if top
      helper.count.times do |i|
        leaf = helper.leaf_at(i)
        candidates << leaf if leaf.is_a?(Sketchup::Face)
      end
      candidates.uniq.find { |face| expression_for(face) } || candidates.first
    end

    def expression_for(face)
      group = owner_group(face)
      return nil unless group
      # 只认当前柜体里的板件，避免点到旁边柜体的同 ID 板件。
      return nil if @cabinet && !inside_cabinet?(group)
      face_name = face_name_for(face.normal)
      return nil unless face_name
      # 优先用板件上的稳定 ID：禁用板件重新生成后编号不变，
      # 拾取不会按当前柜体重新编号而指向另一块板。
      board_id = group.get_attribute('Sulinecad', 'board_id')
      return "b#{board_id.to_i}_#{face_name}" unless board_id.nil?
      # 旧柜体没有 ID 时回退几何匹配。
      bounds = group.bounds
      min = [bounds.min.x, bounds.min.y, bounds.min.z].map { |v| v * MM_PER_INCH }
      max = [bounds.max.x, bounds.max.y, bounds.max.z].map { |v| v * MM_PER_INCH }
      index = @boards.each_index.find do |i|
        board = @boards[i]
        near(board['x0'], min[0]) && near(board['y0'], min[1]) && near(board['z0'], min[2]) &&
          near(board['x1'], max[0]) && near(board['y1'], max[1]) && near(board['z1'], max[2])
      end
      return nil unless index
      "b#{index}_#{face_name}"
    end

    def near(actual, expected)
      (actual.to_f - expected).abs <= MATCH_TOL_MM
    end

    # group 的直接父级就是当前柜体的 definition 才算命中。
    # 注意 Group 内实体的 parent 是 ComponentDefinition，不是 Entities。
    def inside_cabinet?(group)
      cabinet_definition = @cabinet.respond_to?(:definition) ? @cabinet.definition : nil
      !cabinet_definition.nil? && group.parent == cabinet_definition
    rescue StandardError
      false
    end

    def owner_group(face)
      parent = face.parent
      # Group 内的面，parent 是 group.definition（不是 Entities）。
      # 通过 definition.instances 找回对应的 Group。
      if parent.is_a?(Sketchup::ComponentDefinition)
        group = parent.instances.find { |instance| instance.is_a?(Sketchup::Group) }
        return group if group
      end
      parent = parent.parent while parent.is_a?(Sketchup::Entities)
      parent.is_a?(Sketchup::Group) ? parent : nil
    end

    def face_name_for(normal)
      if normal.x < -0.5 then 'x0'
      elsif normal.x > 0.5 then 'x1'
      elsif normal.y < -0.5 then 'y0'
      elsif normal.y > 0.5 then 'y1'
      elsif normal.z < -0.5 then 'z0'
      elsif normal.z > 0.5 then 'z1'
      end
    end
  end
end
