# frozen_string_literal: true

require_relative 'cabinet_type'
require_relative 'cad_source'

module Sulinecad
  # 菜单命令“从 CAD 粘贴”：读取剪贴板里的 AutoCAD 图形 → 导入为组件定义
  # → 几何居中 → 进入鼠标放置模式（点击落位）。
  module CadPaste
    def self.activate
      result = paste
      Sketchup.set_status_text(result[:message])
      result[:definition]
    end

    # 进入鼠标放置模式：读剪贴板 → 导入 → 居中 → 交给 PlacementTool。
    # on_placed: 放置成功后回调（可选），用于自动转柜体等后续动作。
    # 返回 { ok:, message:, definition:, source: }；不弹窗，便于控制台 / 自动化调用。
    def self.paste(model = Sketchup.active_model, on_placed: nil)
      result = load_definition(model)
      return result if result[:definition].nil?

      model.select_tool(PlacementTool.new(model, result[:definition], on_placed: on_placed))
      result.merge(message: "已读取 #{File.basename(result[:source])}，移动鼠标后点击放置。")
    rescue StandardError => e
      DebugLog.log("CadPaste FAILED: #{e.message}")
      failure("从 CAD 粘贴失败：#{e.message}")
    end

    # 读剪贴板 → 导入 → 居中 → 恢复相机。返回 { ok:, message:, definition:, source: }。
    def self.load_definition(model = Sketchup.active_model)
      return failure('请先打开一个 SketchUp 模型。') if model.nil?
      unless ClipboardReader.supported?
        return failure('“从 CAD 粘贴”目前仅支持 Windows 版 SketchUp。')
      end

      source = ClipboardReader.fetch_dwg
      if source.nil?
        return failure('剪贴板中没有 AutoCAD 图形。请先在 CAD 中选中图形并按 Ctrl+C。')
      end

      # SketchUp 的 DWG 导入器会顺带平移视图，导入前后保存/恢复相机，避免视图跳动。
      view = model.active_view
      saved_camera = snapshot_camera(view)

      definition = import_definition(model, source.path)
      if definition.nil?
        restore_camera(view, saved_camera)
        return failure("导入 DWG 失败：#{File.basename(source.path)}")
      end

      center_definition(definition)
      restore_camera(view, saved_camera)
      DebugLog.log("CadPaste: #{source.origin_path} -> #{definition.name} " \
                   "edges=#{definition.entities.grep(Sketchup::Edge).length}")
      { ok: true, message: '', definition: definition, source: source.origin_path }
    end

    # 导入 DWG 并返回新建的组件定义；导入产生的实例会被移除，
    # 交给 PlacementTool 由用户点击创建。
    #
    # 注意：DWG 导入会保留块嵌套，最外层通常是「DWG 文件名」包装定义，
    # 真正的块在里面一层。必须选「最外层根定义」并递归收集边线，
    # 否则会误取某个内层块（例如只拿到抽屉面，丢掉整个床头柜）。
    def self.import_definition(model, path)
      before = model.definitions.to_a
      return nil unless model.import(path)

      added = model.definitions.to_a - before
      definition = outermost_definition(added)
      return nil if definition.nil?

      definition = rename_to_cad_block(definition)
      definition.instances.to_a.each do |instance|
        instance.erase!
      rescue StandardError
        nil
      end
      definition
    rescue StandardError => e
      DebugLog.log("CadPaste import failed: #{e.message}")
      nil
    end

    # 根定义常是「DWG 文件名」包装块（如 A_C866bc6e5.dwg），真正的 CAD 块名
    # 在里面一层（如 衣柜_2026-12-02-15-54-21）。用 CAD 块名重命名根定义，
    # 并标记为 CAD 来源；之后按属性识别，不再依赖文件名里的 dwg。
    # 名称本身已经是可读柜型时保持原样，只补标记。
    def self.rename_to_cad_block(definition)
      return nil if definition.nil?

      if CabinetType.from_name(definition.name)
        return CadSource.mark(definition)
      end

      name = CadSource.cad_block_name(definition)
      if name.nil? || name == definition.name.to_s
        return CadSource.mark(definition)
      end

      old_name = definition.name.to_s
      definition.name = name
      CadSource.mark(definition)
      DebugLog.log("CadPaste: renamed root definition #{old_name} -> #{name}")
      definition
    end

    # 从本次导入新增的定义里挑最外层根：没有被其它新增定义引用的那个。
    # 多个根时取递归边线最多的，保证拿到完整图形而不是某个内层块。
    def self.outermost_definition(added)
      return nil if added.nil? || added.empty?

      referenced = {}
      added.each do |definition|
        definition.entities.each do |entity|
          next unless entity.is_a?(Sketchup::ComponentInstance) || entity.is_a?(Sketchup::Group)

          referenced[entity.definition.entityID] = true
        end
      end
      roots = added.reject { |definition| referenced[definition.entityID] }
      roots = added if roots.empty?
      roots.max_by { |definition| recursive_edge_count(definition) }
    end

    # 递归统计定义里的边线数量（含嵌套块），用于判断哪个根定义内容最完整。
    def self.recursive_edge_count(definition, seen = {})
      return 0 if definition.nil? || seen[definition.object_id]

      seen[definition.object_id] = true
      definition.entities.sum do |entity|
        case entity
        when Sketchup::Edge
          1
        when Sketchup::ComponentInstance, Sketchup::Group
          recursive_edge_count(entity.definition, seen)
        else
          0
        end
      end
    end

    # 把定义几何的 XY 中心移到自身原点，放置时线框才会以光标为中心跟随。
    def self.center_definition(definition)
      center = definition.bounds.center
      return definition if center.x.abs < 1e-6 && center.y.abs < 1e-6

      model = definition.model
      model.start_operation('Sulinecad 居中 CAD 线框', true)
      begin
        translation = Geom::Transformation.translation(
          Geom::Vector3d.new(-center.x, -center.y, 0.0)
        )
        definition.entities.transform_entities(translation, definition.entities.to_a)
        model.commit_operation
      rescue StandardError => e
        model.abort_operation
        DebugLog.log("CadPaste center failed: #{e.message}")
      end
      definition
    end

    def self.failure(message)
      DebugLog.log("CadPaste: #{message}")
      { ok: false, message: message, definition: nil }
    end

    # DWG 导入器会移动相机，这里把相机还原到导入前的位置。
    # 注意 View#camera 返回的是实时对象，必须按数值快照，不能直接保存对象引用。
    def self.snapshot_camera(view)
      camera = view.camera
      { 'eye' => camera.eye.to_a, 'target' => camera.target.to_a, 'up' => camera.up.to_a,
        'perspective' => camera.perspective?, 'fov' => camera.fov, 'height' => camera.height }
    rescue StandardError
      nil
    end

    def self.restore_camera(view, snapshot)
      return if snapshot.nil?

      current = view.camera
      same = (current.eye.to_a.zip(snapshot['eye']).map { |a, b| (a - b).abs }.max < 1e-6) &&
             (current.target.to_a.zip(snapshot['target']).map { |a, b| (a - b).abs }.max < 1e-6)
      return if same

      camera = Sketchup::Camera.new(Geom::Point3d.new(*snapshot['eye']),
                                    Geom::Point3d.new(*snapshot['target']),
                                    Geom::Vector3d.new(*snapshot['up']))
      camera.perspective = snapshot['perspective']
      if snapshot['perspective']
        camera.fov = snapshot['fov']
      else
        camera.height = snapshot['height']
      end
      view.camera = camera
    rescue StandardError => e
      DebugLog.log("CadPaste restore camera failed: #{e.message}")
    end
  end
end
