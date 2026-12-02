# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_bedside.rb'; $su_bedside_test_result
#
# 验证 450x450 床头柜（2026-12-02 纠正，组件#49）与「闭合矩形 = 门板」规则：
#   1) 下格画成闭合矩形时，只在下格出 1 扇门，底板落柜底，不再叠一块底板
#   2) 闭合矩形画在中格时，门跟着画到中格，门后层板从前层之后开始
#   3) 纠正后的 8 块板能建成单列模板，并原样还原
#
# 纯 Ruby 数据，不依赖模型里的样本，也不会改动用户柜体。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/board_semantics.rb lib/loop_finder.rb
   lib/board_relations.rb lib/case_template.rb lib/case_library.rb lib/cabinet_builder.rb]
  .each { |file| load root + file }

module SulinecadBedsideTest
  MM = 25.4
  # 与插件一致：面识别用设置里的 tolerance_mm，不能用板厚的一半。
  FACE_TOL = 0.025 / MM

  # 450x450 床头柜线框（mm）：两侧板 18，两组双横线 182..200 / 382..400，
  # 下格 0..182 用重复线段画成闭合矩形（= 抽屉门）。
  SEGMENTS_MM = [
    [[0.0, 0.0], [450.0, 0.0]],
    [[0.0, 450.0], [0.0, 0.0]],
    [[18.0, 0.0], [432.0, 0.0]],
    [[18.0, 182.0], [18.0, 0.0]],
    [[18.0, 182.0], [432.0, 182.0]],
    [[18.0, 382.0], [432.0, 382.0]],
    [[18.0, 450.0], [18.0, 0.0]],
    [[432.0, 0.0], [432.0, 182.0]],
    [[432.0, 0.0], [432.0, 450.0]],
    [[432.0, 200.0], [18.0, 200.0]],
    [[432.0, 400.0], [18.0, 400.0]],
    [[450.0, 0.0], [450.0, 450.0]],
    [[450.0, 450.0], [0.0, 450.0]]
  ].freeze

  # 同类变体（A_Ccbea519a.dwg#1）：闭合矩形在中格 225..407，下格开放。
  MID_DOOR_SEGMENTS_MM = [
    [[0.0, 0.0], [450.0, 0.0]],
    [[0.0, 450.0], [0.0, 0.0]],
    [[18.0, 182.0], [432.0, 182.0]],
    [[18.0, 225.0], [432.0, 225.0]],
    [[18.0, 382.0], [432.0, 382.0]],
    [[18.0, 407.0], [18.0, 225.0]],
    [[18.0, 450.0], [18.0, 0.0]],
    [[432.0, 0.0], [432.0, 450.0]],
    [[432.0, 200.0], [18.0, 200.0]],
    [[432.0, 225.0], [432.0, 407.0]],
    [[432.0, 400.0], [18.0, 400.0]],
    [[432.0, 407.0], [18.0, 407.0]],
    [[450.0, 0.0], [450.0, 450.0]],
    [[450.0, 450.0], [0.0, 450.0]]
  ].freeze

  BREAKPOINTS = {
    'x' => [0.0, 18.0, 432.0, 450.0],
    'z' => [0.0, 182.0, 200.0, 382.0, 400.0, 450.0]
  }.freeze

  # 人工纠正后的 8 块板（mm，已归一化）。
  CORRECTED = [
    ['左侧板', 'default', 0.0, 0.0, 0.0, 18.0, 402.0, 450.0],
    ['前饰条', '浅灰', 18.0, 0.0, 0.0, 432.0, 18.0, 182.0],
    ['中间横板', 'default', 18.0, 0.0, 182.0, 432.0, 384.0, 200.0],
    ['中间横板', 'default', 18.0, 0.0, 382.0, 432.0, 402.0, 400.0],
    ['', 'default', 18.0, 18.0, 0.0, 432.0, 384.0, 18.0],
    ['背板', 'default', 18.0, 384.0, 0.0, 432.0, 402.0, 382.0],
    ['', 'default', 18.0, 384.0, 400.0, 432.0, 402.0, 450.0],
    ['右侧板', 'default', 432.0, 0.0, 0.0, 450.0, 402.0, 450.0]
  ].map do |name, material, x0, y0, z0, x1, y1, z1|
    {
      'name' => name, 'material' => material, 'board_id' => nil,
      'x0' => x0, 'y0' => y0, 'z0' => z0,
      'x1' => x1, 'y1' => y1, 'z1' => z1
    }
  end.freeze

  def self.run
    check_rule_door_bay
    check_rule_middle_door
    check_rule_switch_off
    check_corrected_template
    'PASS door-bay | PASS middle-door | PASS switch-off | PASS corrected-8-boards'
  end

  # 下格闭合矩形：门只做在下格，底板落柜底，不再在 164..182 叠一块底板。
  def self.check_rule_door_bay
    boards = build_with_rules(SEGMENTS_MM)
    assert(boards.length == 9, "规则生成板数错误：#{boards.length}（预期 9）")

    bottoms = boards.select { |item| item['name'] == '底板' }
    assert(bottoms.length == 1, "底板数量错误：#{bottoms.length}（预期 1）")
    assert(bottoms.first['z0'] == 0.0 && bottoms.first['z1'] == 18.0,
           "底板位置错误：z#{bottoms.first['z0']}..#{bottoms.first['z1']}（预期 0..18）")

    doors = boards.select { |item| item['material'] == '浅灰' }
    assert(doors.length == 1, "门板数量错误：#{doors.length}（预期 1）")
    assert(doors.first['z0'] == 0.0 && doors.first['z1'] == 182.0,
           "门板范围错误：z#{doors.first['z0']}..#{doors.first['z1']}（预期 0..182）")
    assert(doors.first['y0'] == 0.0 && doors.first['y1'] == 18.0,
           '门板应占前层')
  end

  # 闭合矩形在中格：门跟着画到 225..407，门后层板从前层之后开始。
  def self.check_rule_middle_door
    boards = build_with_rules(MID_DOOR_SEGMENTS_MM)
    doors = boards.select { |item| item['material'] == '浅灰' }
    assert(doors.length == 1, "中格门数量错误：#{doors.length}（预期 1）")
    assert(doors.first['z0'] == 225.0 && doors.first['z1'] == 407.0,
           "中格门范围错误：z#{doors.first['z0']}..#{doors.first['z1']}（预期 225..407）")

    behind = boards.select do |item|
      item['name'] == '中间横板' && item['z0'] >= 225.0 && item['z1'] <= 407.0
    end
    assert(!behind.empty?, '中格门后应有层板')
    assert(behind.all? { |item| item['y0'] >= 18.0 },
           '门后层板应从前层之后开始，不能和门板重叠')
  end

  # 关掉开关后回到旧行为：不认重复矩形，只按开间补整面见光板。
  def self.check_rule_switch_off
    boards = build_with_rules(SEGMENTS_MM, 'door_from_duplicate_lines' => false)
    assert(boards.length == 8, "开关关闭后板数错误：#{boards.length}（预期 8）")

    doors = boards.select { |item| item['material'] == '浅灰' }
    assert(doors.length == 1, "开关关闭后门板数量错误：#{doors.length}（预期 1）")
    assert(doors.first['z0'] == 164.0 && doors.first['z1'] == 400.0,
           "开关关闭后应回到整面见光板：z#{doors.first['z0']}..#{doors.first['z1']}（预期 164..400）")

    assert(boards.none? { |item| item['name'] == '底板' },
           '开关关闭后不应补落柜底的底板')
  end

  def self.check_corrected_template
    template = Sulinecad::CaseTemplate.build(CORRECTED, BREAKPOINTS)
    assert(!template.nil?, '纠正件未生成模板')
    assert(template['columns'] == 1, "模板列数错误：#{template['columns']}")
    assert(template['frame'].length == 2, "框架板数错误：#{template['frame'].length}")
    assert(template['column'].length == 6, "每列板数错误：#{template['column'].length}")
    assert(Sulinecad::CaseTemplate.column_count(template, BREAKPOINTS) == 1,
           '单列模板列数错误')
    multi = { 'x' => [0.0, 18.0, 200.0, 300.0, 432.0, 450.0], 'z' => BREAKPOINTS['z'] }
    assert(Sulinecad::CaseTemplate.column_count(template, multi) == 3,
           '多列图纸列数错误（单列模板不应套到多列）')

    boards = Sulinecad::CaseTemplate.boards(template, BREAKPOINTS, settings)
    assert(boards.length == 8, "模板还原板数错误：#{boards.length}（预期 8）")
    %w[见光板 横向板].each do |name|
      assert(boards.none? { |item| item['name'] == name }, "纠正件不应有#{name}")
    end

    door = boards.select { |item| item['material'] == '浅灰' }
    assert(door.length == 1, "门板数量错误：#{door.length}（预期 1）")
    assert(door.first['z0'] == 0.0 && door.first['z1'] == 182.0,
           "门板高度错误：z#{door.first['z0']}..#{door.first['z1']}（预期 0..182）")

    base = boards.find { |item| item['z0'] == 0.0 && item['z1'] == 18.0 }
    assert(!base.nil?, '缺少落柜底的底板')

    back = boards.select { |item| item['y0'] == 384.0 && item['y1'] == 402.0 }
    assert(back.length == 2, "背板分块数量错误：#{back.length}（预期 2）")
    assert(back.map { |item| [item['z0'], item['z1']] }.sort == [[0.0, 382.0], [400.0, 450.0]],
           '背板分块范围错误（预期 0..382 + 400..450）')
  end

  def self.build_with_rules(segments_mm, extra = {})
    segments = segments_mm.map do |a, b|
      [[a[0] / MM, a[1] / MM], [b[0] / MM, b[1] / MM]]
    end
    faces = Sulinecad::LoopFinder.find_faces(segments, FACE_TOL)
    model = Sketchup.active_model
    instance = Sulinecad::CabinetBuilder.build(faces, settings.merge(extra), [0.0, 0.0, 0.0], segments)
    return [] if instance.nil?

    boards = Sulinecad::CaseLibrary.boards_from_entity(instance)
    definition = instance.definition
    instance.erase!
    model.definitions.remove(definition) if definition.instances.empty?
    boards
  end

  def self.settings
    { 'board_thickness_mm' => 18.0, 'depth_mm' => 402.0, 'name_prefix' => '柜体-',
      'thin_panel_material' => '浅灰', 'body_material' => 'default' }
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_bedside_test_result = SulinecadBedsideTest.run
