# frozen_string_literal: true

require 'sketchup.rb'
require 'extensions.rb'

require_relative 'lib/settings'
require_relative 'lib/debug_log'
require_relative 'lib/cabinet_type'
require_relative 'lib/cad_source'
require_relative 'lib/board_semantics'
require_relative 'lib/loop_finder'
require_relative 'lib/structural_graph'
require_relative 'lib/structural_analyzer'
require_relative 'lib/graph_generation'
require_relative 'lib/structure_preview_tool'
require_relative 'lib/structure_cross_check'
require_relative 'lib/structure_cross_check_runner'
require_relative 'lib/cabinet_builder'
require_relative 'lib/rule_engine'
require_relative 'lib/generation_trace'
require_relative 'lib/trace_inspector_tool'
require_relative 'lib/trial_compare'
require_relative 'lib/trial_compare_tool'
require_relative 'lib/l2_trainer'
require_relative 'lib/case_library'
require_relative 'lib/correction_analyzer'
require_relative 'lib/correction_report'
require_relative 'lib/rule_validator'
require_relative 'lib/auto_reload'
require_relative 'lib/pick_face_tool'
require_relative 'lib/clipboard_reader'
require_relative 'lib/placement_tool'
require_relative 'lib/cad_paste'
require_relative 'lib/inspector'
require_relative 'ui/settings_dialog'
require_relative 'ui/board_relations_dialog'

module Sulinecad
  VERSION = '1.58.0'
  MM_PER_INCH = 25.4

  def self.activate
    model = Sketchup.active_model
    if model.nil?
      UI.messagebox('请先打开一个 SketchUp 模型。')
      return nil
    end

    # 有选中对象：直接用选中的对象转柜体。
    return finish(generate) unless model.selection.empty?

    # 没选中对象：剪贴板里有 CAD 内容就先粘贴（跟随鼠标放置），落位后自动转柜体。
    if ClipboardReader.available?
      pasted = CadPaste.paste(model, on_placed: method(:generate_after_placement))
      unless pasted[:ok]
        UI.messagebox(pasted[:message])
        return nil
      end
      Sketchup.set_status_text(pasted[:message])
      return nil
    end

    # 剪贴板也没有：模型里已有 DWG 线框就直接转，否则弹窗提示。
    if collect_cad_segments(model)[:segments].empty?
      UI.messagebox("没有可转换的内容。\n\n" \
                    "请先在 AutoCAD 中选中图形并按 Ctrl+C，或先选中 SketchUp 中的线框，" \
                    "再执行“闭合线框转柜体”。")
      return nil
    end

    finish(generate)
  end

  # 鼠标放置完成后的回调：选中刚放置的线框，弹窗询问深度，再转柜体。
  # depth 为显式指定的深度（mm，测试/自动化用）；nil 表示弹窗，默认上次深度。
  def self.generate_after_placement(instance, depth: nil)
    model = Sketchup.active_model
    model.selection.clear
    model.selection.add(instance)
    chosen = depth.nil? ? ask_depth : depth.to_f
    if chosen.nil? || !chosen.positive?
      Sketchup.set_status_text('已放置线框，未生成柜体（未输入深度）。')
      return nil
    end
    finish(generate(nil, { 'depth_mm' => chosen }))
  end

  # 落位后弹窗输入柜体深度，默认上次使用的深度（首次用设置里的 depth_mm）。
  # 取消返回 nil，不生成柜体，保留刚放置的线框。
  def self.ask_depth
    settings = Settings.load
    default = default_depth(settings)
    result = UI.inputbox(['柜体深度 (mm)'], [format('%.1f', default)], 'Sulinecad 柜体深度')
    return nil if result == false

    text = Array(result).first.to_s.strip
    depth = text.empty? ? default : text.to_f
    depth = default unless depth.positive?
    Settings.save('last_depth_mm' => depth)
    depth
  rescue StandardError => e
    DebugLog.log("ask_depth failed: #{e.message}")
    Settings.load['depth_mm'].to_f
  end

  # 深度输入框默认值：上次确认的深度；没有或无效时用设置里的 depth_mm。
  def self.default_depth(settings = Settings.load)
    last = settings['last_depth_mm'].to_f
    last.positive? ? last : settings['depth_mm'].to_f
  end

  def self.finish(result)
    Sketchup.set_status_text(result[:message])
    result[:instances]
  end

  # 核心流程：不弹窗，便于控制台 / 自动化测试调用。
  # 返回 { message:, instances:, faces: }
  # 不依赖用户选中模型：自动查找定义名含 DWG 的组件作为输入。
  def self.generate(segments = nil, settings_override = nil)
    model = Sketchup.active_model
    return { message: '请先打开一个 SketchUp 模型。', instances: [], faces: [] } if model.nil?

    settings = Settings.load
    settings.merge!(settings_override) if settings_override.is_a?(Hash)
    source = segments.nil? ? collect_cad_segments(model) : { segments: segments, origin: [0.0, 0.0, 0.0] }
    segments = source[:segments]
    DebugLog.log("generate: version=#{VERSION} segments=#{segments.length} " \
                 "sources=#{source[:sources]}")
    return { message: '未找到边线。请在模型中放入从 CAD 粘贴的线框。',
             instances: [], faces: [] } if segments.empty?

    # 使用 CAD 局部坐标：面的 Y 直接对应柜体高度方向（世界 Z）。
    # 保留所有面（含细条），由 CabinetBuilder 一次性识别侧板/横板/背板/格板。
    faces = LoopFinder.find_faces(segments, settings['tolerance_mm'].to_f / MM_PER_INCH)
    DebugLog.log("generate: faces=#{faces.length}")
    return { message: '未找到有效的闭合线框。请确认线条首尾相连且构成平面区域。',
             instances: [], faces: [] } if faces.empty?

    # 案例库优先：线框签名命中已启用案例时直接按人工纠正的板件清单恢复，
    # 跳过规则推断。shift 计算与 CabinetBuilder 的归一化保持一致。
    all_points = faces.flatten(1)
    shift_x = all_points.map { |point| point[0] }.min || 0.0
    shift_y = all_points.map { |point| point[1] }.min || 0.0
    matched_case = settings['use_cases'] ? CaseLibrary.find(segments, settings, source[:cabinet_type]) : nil
    breakpoints = CaseLibrary.breakpoints_from_segments(segments)

    created = []
    model.start_operation('Sulinecad 闭合线框转柜体', true)
    begin
      if matched_case
        Sulinecad::GenerationTrace.start(
          'method' => 'case',
          'case_id' => matched_case['id'],
          'matched_by' => matched_case['matched_by'] || 'signature'
        )
        instance = CaseLibrary.build(matched_case, settings, source[:origin], shift_x, shift_y, breakpoints)
        DebugLog.log("generate: case hit id=#{matched_case['id']} boards=#{matched_case['boards'].length} " \
                     "by=#{matched_case['matched_by'] || 'signature'}")
      else
        instance = CabinetBuilder.build(faces, settings, source[:origin], segments)
      end
      if instance
        Sulinecad::GenerationTrace.context_merge(
          'segments' => segments.length,
          'cabinet_type' => source[:cabinet_type].to_s,
          'source_name' => source[:source_name].to_s
        )
        # 案例匹配过程（候选、命中方式、拒绝原因）一起存进生成记录，
        # 面板才能回答「为什么没命中案例、最后走了哪条路」。
        if settings['use_cases'] && CaseLibrary.match_trace
          Sulinecad::GenerationTrace.context_merge('case_match' => CaseLibrary.match_trace)
        end
        Sulinecad::GenerationTrace.attach(instance)
        created << instance
      end
      model.commit_operation
    rescue StandardError => e
      model.abort_operation
      DebugLog.log("generate FAILED: #{e.message}")
      return { message: "生成失败：#{e.message}", instances: [], faces: [] }
    end
    DebugLog.log("generate: done instances=#{created.length}")
    { message: "已生成 #{created.length} 个柜体。", instances: created, faces: faces }
  end

  # 收集输入线段：有选择集时优先用选中的线框组件；否则自动按几何签名
  # 分组查找 DWG 组件，取重复最多的一组，避免混合不同内容的 DWG。
  # 返回 { segments:, origin:, sources: }，线段使用源组件的局部坐标，
  # origin 为源组件的世界插入点 [x, y, z]，用于相对定位。
  def self.collect_cad_segments(model)
    selection = model.selection
    if selection.length.positive?
      chosen = selection.to_a.find do |entity|
        CadSource.source?(entity)
      end || selection.first
      if chosen
        segments = []
        layers = []
        ids = []
        origin = [0.0, 0.0, 0.0]
        case chosen
        when Sketchup::Edge
          segments << [[chosen.start.position.x, chosen.start.position.y],
                       [chosen.end.position.x, chosen.end.position.y]]
          layers << chosen.layer.name
          ids << chosen.persistent_id
        when Sketchup::ComponentInstance
          LoopFinder.collect_edges(chosen.definition.entities, nil, segments, layers, ids)
          origin = chosen.transformation.origin.to_a
        when Sketchup::Group
          LoopFinder.collect_edges(chosen.entities, nil, segments, layers, ids)
          origin = chosen.transformation.origin.to_a
        end
        DebugLog.log("collect_cad_segments: using selection #{chosen.class} " \
                     "#{chosen.respond_to?(:definition) ? chosen.definition.name : ''} segments=#{segments.length}")
        return { segments: segments, layers: layers, entity_ids: ids, origin: origin, sources: 1,
                 source_name: chosen.respond_to?(:definition) ? chosen.definition.name : nil,
                 cabinet_type: CabinetType.from_entity(chosen) }
      end
    end

    dwgs = model.entities.grep(Sketchup::ComponentInstance).select do |entity|
      CadSource.source?(entity)
    end
    segments = []
    layers = []
    ids = []
    if dwgs.any?
      groups = dwgs.group_by { |entity| geometry_signature(entity) }
      sources = groups.values.max_by(&:length)
      source = sources.last
      LoopFinder.collect_edges(source.definition.entities, nil, segments, layers, ids)
      origin = source.transformation.origin.to_a
      DebugLog.log("collect_cad_segments: #{dwgs.length} DWG(s), #{groups.length} geometry group(s), " \
                   "using #{sources.length} copy/copies of #{source.definition.name} " \
                   "origin=#{origin.map { |v| v.round(3) }.inspect}")
      return { segments: segments, layers: layers, entity_ids: ids, origin: origin, sources: sources.length,
               source_name: source.definition.name,
               cabinet_type: CabinetType.from_entity(source) }
    end

    selection = model.selection
    targets = selection.length.positive? ? selection.to_a : model.active_entities.to_a
    targets.each do |entity|
      case entity
      when Sketchup::Edge
        segments << [[entity.start.position.x, entity.start.position.y],
                     [entity.end.position.x, entity.end.position.y]]
        layers << entity.layer.name
        ids << entity.persistent_id
      when Sketchup::ComponentInstance
        LoopFinder.collect_edges(entity.definition.entities, entity.transformation, segments, layers, ids)
      when Sketchup::Group
        LoopFinder.collect_edges(entity.entities, entity.transformation, segments, layers, ids)
      end
    end
    DebugLog.log("collect_cad_segments: fallback to #{targets.length} selected/context entity(s)")
    { segments: segments, layers: layers, entity_ids: ids, origin: [0.0, 0.0, 0.0], sources: 0,
      source_name: nil,
      cabinet_type: targets.map { |entity| CabinetType.from_entity(entity) }.compact.first }
  end

  # 兼容旧调用：只返回线段数组。
  def self.collect_segments(model)
    collect_cad_segments(model)[:segments]
  end

  # 用递归边线端点集合作为几何签名，区分不同内容的 DWG 线框。
  # 必须递归：DWG 导入后最外层是文件名包装定义，直接边线可能为空，
  # 真正的图形在嵌套块里。
  def self.geometry_signature(entity)
    definition = entity.respond_to?(:definition) ? entity.definition : entity
    segments = LoopFinder.collect_edges(definition.entities)
    segments.map do |a, b|
      [a[0], a[1], b[0], b[1]].map { |v| v.round(4) }.sort
    end.sort.inspect
  end

  def self.valid_face?(face, settings)
    xs = face.map { |point| point[0] }
    ys = face.map { |point| point[1] }
    width_mm = (xs.max - xs.min) * MM_PER_INCH
    height_mm = (ys.max - ys.min) * MM_PER_INCH
    area_mm2 = LoopFinder.signed_area(face).abs * MM_PER_INCH * MM_PER_INCH
    min_dimension = settings['min_dimension_mm'].to_f
    min_area = settings['min_area_m2'].to_f * 1_000_000
    width_mm >= min_dimension && height_mm >= min_dimension && area_mm2 >= min_area
  end

  # 已注册的 UI::Command，供菜单 / 工具栏 / 测试复用。
  def self.commands
    @commands ||= {}
  end

  # 开发用热重载：重新加载全部源码，无需重启 SketchUp。
  # 菜单命令的 block 按常量名调用模块方法，重载后自动指向新实现，因此不必重建菜单。
  def self.reload
    model = Sketchup.active_model
    model.select_tool(nil) if model

    files = %w[
      lib/settings.rb lib/debug_log.rb lib/cabinet_type.rb lib/cad_source.rb lib/loop_finder.rb lib/board_relations.rb
      lib/board_semantics.rb
      lib/structural_graph.rb
      lib/structural_analyzer.rb
      lib/graph_generation.rb
      lib/structure_preview_tool.rb
      lib/structure_cross_check.rb lib/structure_cross_check_runner.rb
      lib/case_template.rb lib/cabinet_builder.rb lib/rule_engine.rb lib/clipboard_reader.rb
      lib/pick_face_tool.rb lib/placement_tool.rb lib/cad_paste.rb lib/inspector.rb
      lib/case_library.rb lib/correction_analyzer.rb
      lib/feature_extractor.rb lib/threshold_learner.rb lib/generation_trace.rb
      lib/trace_inspector_tool.rb lib/trial_compare.rb lib/trial_compare_tool.rb
      lib/l2_trainer.rb
      lib/correction_report.rb lib/rule_validator.rb lib/auto_reload.rb
      ui/settings_dialog.rb ui/board_relations_dialog.rb ui/correction_report_dialog.rb
    ]
    files.each { |file| load File.join(__dir__, file) }

    # 重新定义 VERSION 等常量前先移除，避免 "already initialized constant" 警告。
    %i[VERSION MM_PER_INCH].each do |name|
      send(:remove_const, name) if const_defined?(name, false)
    end
    load File.join(__dir__, 'sulinecad.rb')

    # file_loaded? 守卫让 reload 不重建菜单，这里把新增命令补进已有子菜单。
    if $sulinecad_submenu
      # 兼容 1.40.9 的旧标记，避免升级后重复补加已有命令。
      $sulinecad_added_commands ||= { trace: !!$sulinecad_trace_added }
      unless $sulinecad_added_commands[:trace]
        $sulinecad_submenu.add_item(trace_command_obj)
        $sulinecad_added_commands[:trace] = true
        DebugLog.log('reload: added 查看生成依据 to existing menu')
      end
      unless $sulinecad_added_commands[:trace_inspector]
        $sulinecad_submenu.add_item(trace_inspector_command_obj)
        $sulinecad_added_commands[:trace_inspector] = true
        DebugLog.log('reload: added 点选查看依据 to existing menu')
      end
      unless $sulinecad_added_commands[:trial_compare]
        $sulinecad_submenu.add_item(trial_compare_command_obj)
        $sulinecad_added_commands[:trial_compare] = true
        DebugLog.log('reload: added 试算对比 to existing menu')
      end
      unless $sulinecad_added_commands[:l2_import]
        $sulinecad_submenu.add_item(l2_import_command_obj)
        $sulinecad_added_commands[:l2_import] = true
        DebugLog.log('reload: added L2 导入纠正报告 to existing menu')
      end
      unless $sulinecad_added_commands[:l2_capture]
        $sulinecad_submenu.add_item(l2_capture_command_obj)
        $sulinecad_added_commands[:l2_capture] = true
        DebugLog.log('reload: added L2 记录柜体修改 to existing menu')
      end
      unless $sulinecad_added_commands[:l2_summary]
        $sulinecad_submenu.add_item(l2_summary_command_obj)
        $sulinecad_added_commands[:l2_summary] = true
        DebugLog.log('reload: added L2 学习结果 to existing menu')
      end
      unless $sulinecad_added_commands[:structure_preview]
        $sulinecad_submenu.add_item(structure_preview_command_obj)
        $sulinecad_added_commands[:structure_preview] = true
        DebugLog.log('reload: added 结构分析预览 to existing menu')
      end
      unless $sulinecad_added_commands[:structure_cross_check]
        $sulinecad_submenu.add_item(structure_cross_check_command_obj)
        $sulinecad_added_commands[:structure_cross_check] = true
        DebugLog.log('reload: added 结构交叉验证 to existing menu')
      end
    end

    # 测试用的临时覆盖不跨重载保留，避免上次实验的路径残留。
    L2Trainer.path = nil if defined?(L2Trainer)
    ThresholdLearner.clear_override if defined?(ThresholdLearner) && ThresholdLearner.respond_to?(:clear_override)

    message = "Sulinecad 已热重载 v#{VERSION}"
    Sketchup.set_status_text(message)
    DebugLog.log(message)
    message
  rescue StandardError => e
    DebugLog.log("Sulinecad reload FAILED: #{e.message}")
    "热重载失败：#{e.message}"
  end

  # 「查看生成依据」命令，供首次注册菜单和热重载补加共用。
  def self.trace_command_obj
    cmd = UI::Command.new('查看生成依据') do
      model = Sketchup.active_model
      instance = model && model.selection.to_a.find { |e| e.respond_to?(:definition) }
      if instance.nil?
        UI.messagebox('请先选中一个由 Sulinecad 生成的柜体。')
      else
        UI.messagebox(GenerationTrace.summary(instance))
      end
    end
    cmd.menu_text = '查看生成依据'
    cmd.status_bar_text = '查看选中柜体的生成条件、板件来源与阈值'
    cmd.tooltip = '查看生成依据（排错 / L2 样本）'
    cmd.set_validation_proc do
      model = Sketchup.active_model
      model && model.selection.length == 1 ? MF_ENABLED : MF_DISABLED
    end
    cmd
  end

  # 「点选查看依据」命令：激活只读拾取工具，点板高亮并解释原因。
  def self.trace_inspector_command_obj
    cmd = UI::Command.new('点选查看依据') do
      Sketchup.active_model.select_tool(TraceInspectorTool.new)
    end
    cmd.menu_text = '点选查看依据'
    cmd.status_bar_text = '点柜体板件，高亮板件与参照线并显示生成依据（Esc 退出）'
    cmd.tooltip = '点选查看依据（只读，不修改模型）'
    cmd.set_validation_proc { Sketchup.active_model ? MF_ENABLED : MF_DISABLED }
    cmd
  end

  # 「试算对比」命令：同一线框按当前/候选参数各生成一次，叠加显示变化。
  def self.trial_compare_command_obj
    cmd = UI::Command.new('试算对比...') { TrialCompare.run_interactive }
    cmd.menu_text = '试算对比...'
    cmd.status_bar_text = '选中源线框，比较改一个参数后新增/消失/移动的板件（只读）'
    cmd.tooltip = '试算对比（不保存模型）'
    cmd.set_validation_proc { Sketchup.active_model ? MF_ENABLED : MF_DISABLED }
    cmd
  end

  # 「结构分析预览」命令：只读显示板件 / 拼接 / 正面区域 / 开放空间。
  def self.structure_preview_command_obj
    cmd = UI::Command.new('结构分析预览') { StructurePreview.run }
    cmd.menu_text = '结构分析预览'
    cmd.status_bar_text = '选中 CAD 线框，预览结构理解结果（蓝=板件 橙=拼接 白=正面 绿=开放）'
    cmd.tooltip = '结构分析预览（只读，不修改模型）'
    cmd.set_validation_proc { Sketchup.active_model ? MF_ENABLED : MF_DISABLED }
    cmd
  end

  # 「结构交叉验证」命令：对模型里的 DWG 源临时生成柜体，比对分析与生成的分段。
  def self.structure_cross_check_command_obj
    cmd = UI::Command.new('结构交叉验证') do
      results = StructureCrossCheckRunner.run do |index, total, name|
        Sketchup.status_text = "结构交叉验证 #{index + 1}/#{total}：#{name}"
      end
      Sketchup.status_text = ''
      summary = StructureCrossCheckRunner.summary(results)
      DebugLog.log(summary)
      UI.messagebox(summary)
    end
    cmd.menu_text = '结构交叉验证'
    cmd.status_bar_text = '比对结构分析结论与实际生成板件（临时生成后立即删除）'
    cmd.tooltip = '结构交叉验证（只读，不保留临时柜体）'
    cmd.set_validation_proc { Sketchup.active_model ? MF_ENABLED : MF_DISABLED }
    cmd
  end

  # 「L2 导入纠正报告」命令：选报告 JSON，导入样本库并重新学习。
  def self.l2_import_command_obj
    cmd = UI::Command.new('L2 导入纠正报告...') { L2Trainer.import_interactive }
    cmd.menu_text = 'L2 导入纠正报告...'
    cmd.status_bar_text = '选择纠正报告 JSON，导入 L2 样本库并重新学习'
    cmd.tooltip = 'L2 导入纠正报告（样本库在本机）'
    cmd.set_validation_proc { Sketchup.active_model ? MF_ENABLED : MF_DISABLED }
    cmd
  end

  # 「L2 记录柜体修改」命令：选中改过的柜体，直接和生成记录对比记样本。
  def self.l2_capture_command_obj
    cmd = UI::Command.new('L2 记录柜体修改') { L2Trainer.capture_interactive }
    cmd.menu_text = 'L2 记录柜体修改'
    cmd.status_bar_text = '选中手动改过的生成柜体，与生成记录对比并记入 L2 样本库'
    cmd.tooltip = 'L2 记录柜体修改（不用导出报告）'
    cmd.set_validation_proc { Sketchup.active_model ? MF_ENABLED : MF_DISABLED }
    cmd
  end

  # 「L2 学习结果」命令：显示当前样本数和规则候选。
  def self.l2_summary_command_obj
    cmd = UI::Command.new('L2 学习结果') { UI.messagebox(L2Trainer.summary) }
    cmd.menu_text = 'L2 学习结果'
    cmd.status_bar_text = '查看 L2 样本数量、规则候选和来源'
    cmd.tooltip = 'L2 学习结果'
    cmd.set_validation_proc { Sketchup.active_model ? MF_ENABLED : MF_DISABLED }
    cmd
  end

  # 用 UI::Command 注册菜单命令：带菜单文字、状态栏提示、工具提示与可用性校验。
  def self.register_ui
    paste_command = UI::Command.new('从 CAD 粘贴') { CadPaste.activate }
    paste_command.menu_text = '从 CAD 粘贴'
    paste_command.status_bar_text = '读取剪贴板中的 AutoCAD 图形，移动鼠标点击放置'
    paste_command.tooltip = '从 CAD 粘贴'
    paste_command.set_validation_proc { Sketchup.active_model ? MF_ENABLED : MF_DISABLED }

    generate_command = UI::Command.new('闭合线框转柜体') { activate }
    generate_command.menu_text = '闭合线框转柜体'
    generate_command.status_bar_text = '将 CAD 粘贴的闭合线框转换为柜体组件'
    generate_command.tooltip = '闭合线框转柜体'
    generate_command.set_validation_proc { Sketchup.active_model ? MF_ENABLED : MF_DISABLED }

    settings_command = UI::Command.new('设置...') { SettingsDialog.show }
    settings_command.menu_text = '设置...'
    settings_command.status_bar_text = '打开 Sulinecad 设置对话框'
    settings_command.tooltip = '设置 Sulinecad 参数'

    save_case_command = UI::Command.new('保存为案例') do
      UI.messagebox(CaseLibrary.save_from_selection)
    end
    save_case_command.menu_text = '保存为案例'
    save_case_command.status_bar_text = '选中源线框与人工纠正柜体后保存为案例'
    save_case_command.tooltip = '保存选中线框与柜体为案例'
    save_case_command.set_validation_proc do
      model = Sketchup.active_model
      model && model.selection.length >= 2 ? MF_ENABLED : MF_DISABLED
    end

    case_library_command = UI::Command.new('案例库...') { CaseLibrary.show_dialog }
    case_library_command.menu_text = '案例库...'
    case_library_command.status_bar_text = '查看、启停与删除已保存案例'
    case_library_command.tooltip = '管理案例库'

    relations_command = UI::Command.new('板件关系编辑器...') do
      result = BoardRelationsDialog.show
      UI.messagebox(result) if result.is_a?(String)
    end
    relations_command.menu_text = '板件关系编辑器...'
    relations_command.status_bar_text = '编辑选中柜体的板件关系并预览参数变化'
    relations_command.tooltip = '编辑板件关系（贴齐/偏移/禁用）'
    relations_command.set_validation_proc do
      model = Sketchup.active_model
      model && model.selection.length >= 1 ? MF_ENABLED : MF_DISABLED
    end

    report_command = UI::Command.new('导出纠正报告') { CorrectionReport.export }
    report_command.menu_text = '导出纠正报告'
    report_command.status_bar_text = '选中源线框、生成柜体、纠正柜体后导出差异报告'
    report_command.tooltip = '导出纠正差异报告（JSON）'
    report_command.set_validation_proc do
      model = Sketchup.active_model
      model && model.selection.length >= 3 ? MF_ENABLED : MF_DISABLED
    end

    trace_command = trace_command_obj
    trace_inspector_command = trace_inspector_command_obj
    trial_compare_command = trial_compare_command_obj
    structure_preview_command = structure_preview_command_obj
    structure_cross_check_command = structure_cross_check_command_obj
    l2_import_command = l2_import_command_obj
    l2_capture_command = l2_capture_command_obj
    l2_summary_command = l2_summary_command_obj

    inspect_command = UI::Command.new('检查导入对象') do
      UI.messagebox(Inspector.export)
    end
    inspect_command.menu_text = '检查导入对象'
    inspect_command.status_bar_text = '导出选中对象的块名、图层与嵌套结构（JSON）'
    inspect_command.tooltip = '检查 DWG 导入后保留了哪些块名和图层'
    inspect_command.set_validation_proc do
      Sketchup.active_model ? MF_ENABLED : MF_DISABLED
    end

    reload_command = UI::Command.new('重新加载插件（开发）') { reload }
    reload_command.menu_text = '重新加载插件（开发）'
    reload_command.status_bar_text = '无需重启 SketchUp，重新加载全部源码'
    reload_command.tooltip = '热重载（开发用）'

    commands[:paste] = paste_command
    commands[:generate] = generate_command
    commands[:save_case] = save_case_command
    commands[:case_library] = case_library_command
    commands[:relations] = relations_command
    commands[:correction_report] = report_command
    commands[:trace] = trace_command
    commands[:trace_inspector] = trace_inspector_command
    commands[:trial_compare] = trial_compare_command
    commands[:structure_preview] = structure_preview_command
    commands[:structure_cross_check] = structure_cross_check_command
    commands[:l2_import] = l2_import_command
    commands[:l2_capture] = l2_capture_command
    commands[:l2_summary] = l2_summary_command
    commands[:inspect] = inspect_command
    commands[:settings] = settings_command
    commands[:reload] = reload_command

    submenu = UI.menu('Plugins').add_submenu('Sulinecad')
    submenu.add_item(paste_command)
    submenu.add_item(generate_command)
    submenu.add_separator
    submenu.add_item(save_case_command)
    submenu.add_item(case_library_command)
    submenu.add_item(relations_command)
    submenu.add_item(report_command)
    submenu.add_item(trace_command)
    submenu.add_item(trace_inspector_command)
    submenu.add_item(trial_compare_command)
    submenu.add_item(structure_preview_command)
    submenu.add_item(structure_cross_check_command)
    submenu.add_item(l2_import_command)
    submenu.add_item(l2_capture_command)
    submenu.add_item(l2_summary_command)
    submenu.add_item(inspect_command)
    submenu.add_separator
    submenu.add_item(settings_command)
    submenu.add_separator
    submenu.add_item(reload_command)
    $sulinecad_submenu = submenu
    $sulinecad_added_commands = {
      trace: true, trace_inspector: true, trial_compare: true,
      structure_preview: true, structure_cross_check: true,
      l2_import: true, l2_capture: true, l2_summary: true
    }
    DebugLog.log("register_ui: registered 17 commands under Plugins/Sulinecad")
  end
end

unless file_loaded?(__FILE__)
  Sulinecad::DebugLog.log("loaded v#{Sulinecad::VERSION}")
  Sulinecad.register_ui
  Sulinecad::AutoReload.start
  file_loaded(__FILE__)
end
