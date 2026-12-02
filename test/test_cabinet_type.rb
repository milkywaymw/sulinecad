# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_cabinet_type.rb'; $su_cabinet_type_test_result
#
# 验证「块名 = 柜类型 + 其余信息」：
#   1) 从块名提取柜类型（衣柜/书桌/床头柜），匿名块不算
#   2) 模版记住左右边框宽度；新图纸漏画右侧板线时能按宽度补回
#   3) 补回后板件与完整图纸一致（右侧板落在 1482..1500）
#
# 纯 Ruby 数据，不依赖模型里的样本，也不会改动用户柜体。

root = File.expand_path('..', __dir__) + '/'
%w[lib/cabinet_type.rb lib/board_relations.rb lib/case_template.rb].each { |file| load root + file }

module SulinecadCabinetTypeTest
  X3 = [0.0, 50.0, 527.33, 1004.67, 1482.0, 1500.0].freeze
  X3_NO_RIGHT = [0.0, 50.0, 527.33, 1004.67, 1500.0].freeze
  # 图纸把左边框画成 18（模板是 50）：边框宽度应由柜型决定，不能多出 32mm 假开间。
  X3_THIN_LEFT = [0.0, 18.0, 527.33, 1004.67, 1482.0, 1500.0].freeze
  Z = [0.0, 600.0, 2100.0, 2750.0, 2800.0].freeze
  # 4 门开放衣柜的源线框：右侧板线没画，列板按等分画（与分隔线差几毫米）。
  X_CORR = [0.0, 50.0, 527.33, 1004.67, 1500.0].freeze

  BOARDS = [
    ['前饰条', 'default', 0.0, 0.0, 0.0, 50.0, 18.0, 2800.0],
    ['左侧板', 'default', 32.0, 18.0, 0.0, 50.0, 402.0, 2800.0],
    ['', '浅灰', 50.0, 0.0, 0.0, 1482.0, 18.0, 600.0],
    ['', '', 50.0, 0.0, 600.0, 527.33, 18.0, 2100.0],
    ['', '', 527.33, 0.0, 600.0, 1004.67, 18.0, 2100.0],
    ['', '', 1004.67, 0.0, 600.0, 1482.0, 18.0, 2100.0],
    ['格子薄板', '浅灰', 50.0, 0.0, 2100.0, 527.33, 18.0, 2750.0],
    ['格子薄板', '浅灰', 527.33, 0.0, 2100.0, 1004.67, 18.0, 2750.0],
    ['格子薄板', '浅灰', 1004.67, 0.0, 2100.0, 1482.0, 18.0, 2750.0],
    ['前饰条', 'default', 50.0, 0.0, 2750.0, 1482.0, 18.0, 2800.0],
    ['', 'default', 50.0, 18.0, 0.0, 1482.0, 384.0, 18.0],
    ['横向板', 'default', 50.0, 18.0, 2750.0, 1482.0, 402.0, 2768.0],
    ['背板', 'default', 50.0, 384.0, 0.0, 1482.0, 402.0, 2750.0],
    ['右侧板', 'default', 1482.0, 0.0, 0.0, 1500.0, 402.0, 2800.0]
  ].map do |name, material, x0, y0, z0, x1, y1, z1|
    {
      'name' => name, 'material' => material, 'board_id' => nil,
      'x0' => x0, 'y0' => y0, 'z0' => z0,
      'x1' => x1, 'y1' => y1, 'z1' => z1
    }
  end.freeze

  # 4 门开放衣柜纠正件：底封板含板厚 0..618，中层开放（无材质）等分，
  # 顶层格子薄板对齐 CAD 分隔线。
  BOARDS_CORR = BOARDS.map(&:dup).tap do |list|
    list[2]['x1'] = 1500.0
    list[2]['z1'] = 618.0
    list[3].merge!('x0' => 50.0, 'x1' => 533.33, 'z0' => 618.0)
    list[4].merge!('x0' => 533.33, 'x1' => 1016.67, 'z0' => 618.0)
    list[5].merge!('x0' => 1016.67, 'x1' => 1500.0, 'z0' => 618.0)
    list[8]['x1'] = 1500.0
    list[9]['x1'] = 1500.0
  end.freeze

  def self.run
    check_types
    check_border_restore
    check_misaligned_columns
    'PASS type-names | PASS subtype | PASS anonymous | PASS border-restore | ' \
      'PASS border-width | PASS misaligned-columns'
  end

  def self.check_types
    {
      '衣柜_2026-12-02-12-52-11#3' => '衣柜',
      '衣柜_封闭' => '衣柜-封闭',
      '衣柜_开放' => '衣柜-开放',
      '衣柜-开放_2026-12-02-12-52-11' => '衣柜-开放',
      '衣柜-封闭#1' => '衣柜-封闭',
      '书桌_2026-12-02-12-41-53#4' => '书桌',
      '床头柜_2026-12-02-13-28-19' => '床头柜',
      '衣柜-3门' => '衣柜',
      '衣柜' => '衣柜'
    }.each do |name, expected|
      actual = Sulinecad::CabinetType.from_name(name)
      assert(actual == expected, "柜类型提取错误：#{name} -> #{actual.inspect}（预期 #{expected}）")
    end

    ['A_C86281ca8.dwg', 'A$C173243e3.DWG', '组件#47', '组#10', '新块.dwg', ''].each do |name|
      assert(Sulinecad::CabinetType.from_name(name).nil?, "匿名块不应有柜类型：#{name}")
    end

    assert(Sulinecad::CabinetType.type_candidates('衣柜-开放') == ['衣柜-开放', '衣柜'],
           '子类型候选错误')
    assert(Sulinecad::CabinetType.type_candidates('书桌2') == ['书桌2', '书桌'],
           '序号回退候选错误')
    assert(Sulinecad::CabinetType.type_candidates('衣柜') == ['衣柜'],
           '基础类型候选错误')
  end

  def self.check_border_restore
    template = Sulinecad::CaseTemplate.build(BOARDS, { 'x' => X3, 'z' => Z })
    assert(!template.nil?, '3 列案例未生成模板')
    assert(template['right_border'].to_f.round(2) == 18.0,
           "模板右边框宽度错误：#{template['right_border'].inspect}")
    assert(template['left_border'].to_f.round(2) == 50.0,
           "模板左边框宽度错误：#{template['left_border'].inspect}")

    full = Sulinecad::CaseTemplate.boards(template, { 'x' => X3, 'z' => Z }, settings)
    restored = Sulinecad::CaseTemplate.boards(template, { 'x' => X3_NO_RIGHT, 'z' => Z }, settings)
    assert(restored.length == full.length, "补边框后板数错误：#{restored.length}（预期 #{full.length}）")

    right = restored.find { |item| item['name'] == '右侧板' }
    assert(!right.nil?, '补边框后没有右侧板')
    assert(right['x0'] == 1482.0 && right['x1'] == 1500.0,
           "右侧板位置错误：#{right['x0']}..#{right['x1']}（预期 1482..1500）")

    doors = restored.count { |item| item['material'] == '浅灰' }
    assert(doors == 4, "门板数错误：#{doors}（预期 4）")

    thin_left = Sulinecad::CaseTemplate.boards(template, { 'x' => X3_THIN_LEFT, 'z' => Z }, settings)
    assert(thin_left.length == full.length,
           "边框宽度不一致时板数错误：#{thin_left.length}（预期 #{full.length}）")
    assert(thin_left.none? { |item| (item['x0'] - 18.0).abs < 0.6 || (item['x1'] - 18.0).abs < 0.6 },
           '边框区被拆出了假开间')
  end

  def self.check_misaligned_columns
    template = Sulinecad::CaseTemplate.build(BOARDS_CORR, { 'x' => X_CORR, 'z' => Z })
    assert(!template.nil?, '等分列板（与分隔线差几毫米）未生成模板')
    assert(template['columns'] == 3, "列数错误：#{template['columns']}")
    assert(template['frame'].length == 8, "框架板数错误：#{template['frame'].length}")
    assert(template['column'].length == 2, "每列板数错误：#{template['column'].length}")

    boards = Sulinecad::CaseTemplate.boards(template, { 'x' => X_CORR, 'z' => Z }, settings)
    assert(boards.length == 14, "4 门开放衣柜板数错误：#{boards.length}（预期 14）")

    middle = boards.select { |item| item['name'].to_s.empty? && item['material'].to_s.empty? }
    assert(middle.length == 3, "中层开放板数错误：#{middle.length}（预期 3）")
    assert(middle.map { |item| item['x0'].round(2) } == [50.0, 527.33, 1004.67],
           "中层板未对齐分隔线：#{middle.map { |item| item['x0'].round(2) }.inspect}")
    assert(middle.all? { |item| item['z0'].round == 618 && item['z1'].round == 2100 },
           '中层板 Z 范围错误')

    doors = boards.count { |item| item['material'] == '浅灰' }
    assert(doors == 4, "门板数错误：#{doors}（预期 4：底封板 + 顶层 3 块）")
  end

  def self.settings
    { 'board_thickness_mm' => 18.0, 'depth_mm' => 402.0, 'name_prefix' => '柜体-',
      'thin_panel_material' => '浅灰', 'body_material' => 'default' }
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_cabinet_type_test_result = SulinecadCabinetTypeTest.run
