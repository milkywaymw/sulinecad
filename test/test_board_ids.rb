# frozen_string_literal: true

# 验证板件稳定 ID：禁用板件重新生成后，拾取仍指向案例原始编号。
#   1) 保存案例时每块板分配稳定 ID（案例原始索引）
#   2) 生成的板件 group 带 ID 属性
#   3) 禁用一块板重新生成后，剩余板件保留原 ID（不重新编号）
#   4) 拾取真实面时用原 ID，不是当前柜体重排后的编号
#   5) 关系锚点按稳定 ID 生成

require 'tmpdir'

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb
   lib/board_relations.rb lib/case_library.rb lib/pick_face_tool.rb
   ui/settings_dialog.rb ui/board_relations_dialog.rb sulinecad.rb].each { |file| load root + file }

module BoardIdTest
  def self.run
    model = Sketchup.active_model
    raise '请先打开模型。' if model.nil?

    saved_selection = model.selection.to_a
    old_path = Sulinecad::CaseLibrary.path
    temp_path = File.join(Dir.tmpdir, 'sulinecad_board_ids_test.json')
    File.delete(temp_path) if File.exist?(temp_path)
    Sulinecad::CaseLibrary.path = temp_path
    created_instances = []
    results = []

    begin
      source = model.entities.grep(Sketchup::ComponentInstance)
                    .find { |entity| entity.definition.name == 'A$Cf15310a7.DWG' }
      ideal = model.entities.to_a.find do |entity|
        entity.respond_to?(:definition) && entity.definition.name == '组件#42'
      end
      raise '缺少测试样本。' unless source && ideal

      settings = Sulinecad::Settings.load
      record = Sulinecad::CaseLibrary.save(source, ideal, '板件 ID 测试')

      # 1) 保存后每块板有稳定 ID，等于原始索引
      ids = record['boards'].map { |board| board['board_id'] }
      assert(ids == (0...record['boards'].length).to_a, "板件 ID 不连续：#{ids.inspect}")
      results << 'PASS save-board-ids'

      # 2) 生成的柜体 group 带 ID 属性
      instance = Sulinecad::CaseLibrary.build(record, settings, source.transformation.origin.to_a)
      created_instances << instance
      groups = instance.definition.entities.grep(Sketchup::Group)
      attr_ids = groups.map { |group| group.get_attribute('Sulinecad', 'board_id') }.compact.sort
      assert(attr_ids == ids, "柜体板件缺少 ID 属性：#{attr_ids.inspect}")
      results << 'PASS build-attributes'

      # 3) 禁用第 2 块后重新生成：剩余板件 ID 保持原值，不重新编号
      disabled_index = 2
      record['relations']['boards'][disabled_index]['disabled'] = true
      Sulinecad::CaseLibrary.update_relations(record['id'], record['relations'])
      pruned = Sulinecad::CaseLibrary.build(record, settings, source.transformation.origin.to_a)
      created_instances << pruned
      pruned_groups = pruned.definition.entities.grep(Sketchup::Group)
      pruned_ids = pruned_groups.map { |group| group.get_attribute('Sulinecad', 'board_id') }.compact.sort
      assert(pruned_ids == ids - [disabled_index], "禁用后 ID 被重排：#{pruned_ids.inspect}")
      results << 'PASS disable-keeps-ids'

      # 4) 拾取真实面：用原 ID，不是当前柜体重排后的编号。
      #    传入当前柜体板件，旧逻辑（几何匹配）会得到重排编号，从而暴露错位。
      target_id = ids.max
      target = pruned_groups.find do |group|
        group.get_attribute('Sulinecad', 'board_id') == target_id
      end
      face = target.entities.grep(Sketchup::Face).first
      tool = Sulinecad::PickFaceTool.new(
        Sulinecad::CaseLibrary.boards_from_entity(pruned), ->(_expression) {}, -> {}, pruned
      )
      expression = tool.send(:expression_for, face)
      assert(expression.start_with?("b#{target_id}_"), "拾取用了重排编号：#{expression}")
      results << 'PASS pick-uses-stable-id'

      # 4b) 只认当前柜体：用另一个柜体做限定，同一块面应被拒绝
      other_tool = Sulinecad::PickFaceTool.new(
        Sulinecad::CaseLibrary.boards_from_entity(pruned), ->(_expression) {}, -> {}, instance
      )
      assert(other_tool.send(:expression_for, face).nil?, '拾取误认了其他柜体的板件')
      results << 'PASS cabinet-scope'

      # 4c) 鼠标入口 API：PickHelper 必须用 picked_face，没有 face 方法
      helper = Sketchup.active_model.active_view.pick_helper
      assert(helper.respond_to?(:picked_face), 'PickHelper 缺少 picked_face')
      assert(!helper.respond_to?(:face), 'PickHelper 不应有 face（旧错误用法）')
      results << 'PASS pickhelper-api'

      # 5) 锚点按稳定 ID 生成，关系仍指向原板
      boards = Sulinecad::CaseLibrary.boards_with_ids(record)
      anchors = Sulinecad::BoardRelations.anchors_for(record['relations']['params'], boards)
      assert(anchors["b#{target_id}_y1"] == boards[target_id]['y1'], '稳定 ID 锚点取值错误')
      results << 'PASS stable-id-anchors'
    ensure
      created_instances.each { |entity| entity.erase! rescue nil }
      Sulinecad::CaseLibrary.path = old_path
      model.selection.clear
      saved_selection.each { |entity| model.selection.add(entity) rescue nil }
      File.delete(temp_path) if File.exist?(temp_path)
    end

    results.join(' | ')
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_board_id_test_result = BoardIdTest.run
