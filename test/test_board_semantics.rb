# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_board_semantics.rb'; $su_board_semantics_test_result
#
# 验证「材质 = 门板材质」这条语义规则：
#   - 材质名等于 door_material（默认 浅灰）→ 门板，其余 → 结构板
#   - door_material 留空 = 关闭判定
#   - boards_from_entity 会给每块板打上 kind（门板/结构板）
#
# 只创建临时定义，不碰用户模型里的柜体。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/board_semantics.rb
   lib/board_relations.rb lib/case_template.rb lib/case_library.rb]
  .each { |file| load root + file }

module SulinecadBoardSemanticsTest
  module_function

  def run
    check_pure_rules
    check_boards_from_entity
    'PASS door-material | PASS empty-disables | PASS board-kind | PASS group-kind'
  end

  def check_pure_rules
    on = { 'door_material' => '浅灰' }
    assert(Sulinecad::BoardSemantics.door_name?('浅灰', on), '浅灰 应判定为门')
    assert(!Sulinecad::BoardSemantics.door_name?('白色', on), '白色 不应判定为门')
    assert(!Sulinecad::BoardSemantics.door_name?('', on), '空材质不应判定为门')
    assert(Sulinecad::BoardSemantics.kind('浅灰', on) == '门板', 'kind 应为门板')
    assert(Sulinecad::BoardSemantics.kind('default', on) == '结构板', 'kind 应为结构板')

    off = { 'door_material' => '' }
    assert(!Sulinecad::BoardSemantics.door_name?('浅灰', off), '留空应关闭判定')
    off_nil = { 'door_material' => nil }
    assert(!Sulinecad::BoardSemantics.door_name?('浅灰', off_nil), 'nil 应关闭判定')

    boards = [{ 'material' => '浅灰' }, { 'material' => 'default' }, { 'material' => '浅灰' }]
    assert(Sulinecad::BoardSemantics.door_count(boards, on) == 2, '门板计数错误')
    assert(Sulinecad::BoardSemantics.door_count(boards, off).zero?, '关闭后门板计数应为 0')
  end

  def check_boards_from_entity
    model = Sketchup.active_model
    suffix = "#{Time.now.to_i}_#{rand(10_000)}"
    definition = model.definitions.add("TEST_SEMANTICS_#{suffix}")

    begin
      material = model.materials['浅灰'] || model.materials.add('浅灰')
      door = add_group(definition.entities)
      door.material = material
      body = add_group(definition.entities)

      boards = Sulinecad::CaseLibrary.boards_from_entity(definition)
      kinds = boards.map { |board| board['kind'] }
      assert(kinds.count('门板') == 1, "门板数量错误：#{kinds.inspect}")
      assert(kinds.count('结构板') == 1, "结构板数量错误：#{kinds.inspect}")

      settings = Sulinecad::Settings.load
      assert(Sulinecad::BoardSemantics.door_group?(door, settings), '组判定应为门板')
      assert(!Sulinecad::BoardSemantics.door_group?(body, settings), '组判定应为结构板')
    ensure
      model.definitions.remove(definition) rescue nil
    end
  end

  def add_group(entities)
    group = entities.add_group
    group.entities.add_face([0, 0, 0], [1, 0, 0], [1, 1, 0], [0, 1, 0])
    group
  end

  def assert(condition, message)
    raise message unless condition
  end
end

$su_board_semantics_test_result = SulinecadBoardSemanticsTest.run
