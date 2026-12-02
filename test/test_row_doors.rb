# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_row_doors.rb'; $su_row_doors_test_result
#
# 验证「通宽横线分出的每一行都要补门板」：
#   - 1500×2800、Y=600/2100 两条通宽横线 → 上下两行各 3 块门板（共 6 块）
#   - 侧板不被横线切成多段（仍是一整块），方便后续人工修改
#   - 740×1100 这种「最低横线就是底板线」的小柜，底带保持开放，不多生成门板
#
# 只用线段构建，不碰用户模型里的柜体。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/board_semantics.rb lib/loop_finder.rb
   lib/board_relations.rb lib/case_template.rb lib/case_library.rb lib/cabinet_builder.rb]
  .each { |file| load root + file }

module SulinecadRowDoorsTest
  MM = 25.4
  module_function

  # 1500×2800 衣柜：外框 + 左侧 50 宽边框 + Y=600/2100/2750 通宽横线 + 两道竖分隔
  TALL = [
    [[-750, -1400], [750, -1400]], [[750, -1400], [750, 1400]],
    [[750, 1400], [-750, 1400]], [[-750, 1400], [-750, -1400]],
    [[-700, 1400], [-700, -1400]],
    [[750, -800], [-700, -800]],
    [[750, 1350], [-700, 1350]],
    [[750, 700], [-700, 700]],
    [[-222.67, 700], [-222.67, 1350]], [[254.67, 700], [254.67, 1350]],
    [[-222.67, -800], [-222.67, 700]], [[254.67, -800], [254.67, 700]]
  ].freeze

  # 740×1100 小柜：最低通宽横线就是底板线（离柜底 18），底带应保持开放
  SMALL = [
    [[-370, -550], [370, -550]], [[370, -550], [370, 550]],
    [[370, 550], [-370, 550]], [[-370, 550], [-370, -550]],
    [[-320, 550], [-320, -550]], [[320, -550], [320, 550]],
    [[320, 500], [-320, 500]],
    [[320, -532], [-320, -532]],
    [[320, -282], [-320, -282]],
    [[0, -282], [0, 500]]
  ].freeze

  def run
    settings = Sulinecad::Settings.load
    tall = build(TALL, settings)
    small = build(SMALL, settings)

    assert(tall.length == 14, "1500x2800 板数错误：#{tall.length}（预期 14）")
    doors = tall.select { |b| b['material'] == '浅灰' }
    assert(doors.length == 6, "门板数错误：#{doors.length}（预期 6）")

    lower = doors.select { |b| b['z0'].round == 600 && b['z1'].round == 2100 }
    upper = doors.select { |b| b['z0'].round == 2100 && b['z1'].round == 2750 }
    assert(lower.length == 3, "下段门板数错误：#{lower.length}（预期 3）")
    assert(upper.length == 3, "上段门板数错误：#{upper.length}（预期 3）")

    sides = tall.select { |b| %w[左侧板 右侧板].include?(b['name']) }
    assert(sides.length == 2, "侧板被切段：#{sides.length} 块（预期 2）")

    small_doors = small.select { |b| b['material'] == '浅灰' }
    assert(small_doors.length == 2, "小柜门板数错误：#{small_doors.length}（预期 2）")
    assert(small.none? { |b| b['z0'].round == 18 && b['z1'].round == 268 },
           '小柜底带不应生成门板')

    'PASS row-doors | PASS door-rows | PASS single-sides | PASS small-guard'
  end

  def build(segments_mm, settings)
    segments = segments_mm.map do |a, b|
      [[a[0] / MM, a[1] / MM], [b[0] / MM, b[1] / MM]]
    end
    tol = (settings['board_thickness_mm'].to_f / MM) * 0.5
    faces = Sulinecad::LoopFinder.find_faces(segments, tol)
    model = Sketchup.active_model
    instance = Sulinecad::CabinetBuilder.build(faces, settings, [0.0, 0.0, 0.0], segments)
    return [] if instance.nil?

    boards = Sulinecad::CaseLibrary.boards_from_entity(instance)
    definition = instance.definition
    instance.erase!
    model.definitions.remove(definition) if definition.instances.empty?
    boards
  end

  def assert(condition, message)
    raise message unless condition
  end
end

$su_row_doors_test_result = SulinecadRowDoorsTest.run
