# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_case_template.rb'; $su_case_template_test_result
#
# 验证「列重复模板」：3 门案例能否复用到 4 门 / 改宽 / 改深。
# 纯 Ruby 数据，不依赖模型里的样本，也不会改动用户柜体。

root = File.expand_path('..', __dir__) + '/'
%w[lib/board_relations.rb lib/case_template.rb].each { |file| load root + file }

module CaseTemplateTest
  X3 = [0.0, 50.0, 527.33, 1004.67, 1482.0, 1500.0].freeze
  Z = [0.0, 600.0, 2100.0, 2750.0, 2800.0].freeze
  X4 = [0.0, 50.0, 508.0, 966.0, 1424.0, 1882.0, 1900.0].freeze
  X3_WIDE = [0.0, 50.0, 560.67, 1071.33, 1582.0, 1600.0].freeze

  # 全正面封板衣柜（3 列）的 14 块板，坐标 mm。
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

  def self.run
    results = []
    template = Sulinecad::CaseTemplate.build(BOARDS, { 'x' => X3, 'z' => Z })
    assert(!template.nil?, '3 列案例未生成模板')
    assert(template['columns'] == 3, "模板列数错误：#{template['columns']}")
    assert(template['frame'].length == 8, "框架板数错误：#{template['frame'].length}")
    assert(template['column'].length == 2, "每列板数错误：#{template['column'].length}")
    results << 'PASS build-template'

    # 1) 同柜型改宽（1600）：仍 14 块，三列按新内宽等分
    wide = Sulinecad::CaseTemplate.boards(template, { 'x' => X3_WIDE, 'z' => Z }, settings(402.0))
    assert(wide.length == 14, "改宽后板数错误：#{wide.length}")
    assert(columns_of(wide) == 3, '改宽后列数错误')
    assert(board(wide, '背板')['x1'] == 1582.0, '改宽后背板未跟随内宽')
    assert(board(wide, '右侧板')['x0'] == 1582.0, '改宽后右侧板位置错误')
    results << 'PASS width'

    # 2) 3 门改 4 门：框架不变，每列板复制成 4 份 -> 16 块
    four = Sulinecad::CaseTemplate.boards(template, { 'x' => X4, 'z' => Z }, settings(402.0))
    assert(four.length == 16, "4 门板数错误：#{four.length}")
    assert(columns_of(four) == 4, '4 门列数错误')
    mids = four.select { |item| item['name'].to_s.empty? && item['z0'] == 600.0 }
    assert(mids.length == 4, "4 门中层封板数错误：#{mids.length}")
    assert(mids.map { |item| item['x0'] } == [50.0, 508.0, 966.0, 1424.0], '4 门中层封板未按列分布')
    assert(board(four, '背板')['x1'] == 1882.0, '4 门背板未跟随内宽')
    assert(board(four, '右侧板')['x0'] == 1882.0, '4 门右侧板位置错误')
    results << 'PASS columns'

    # 3) 深度变化：背板/侧板跟随 settings 深度
    deep = Sulinecad::CaseTemplate.boards(template, { 'x' => X3_WIDE, 'z' => Z }, settings(350.0))
    assert(board(deep, '背板')['y1'] == 350.0, '改深后背板未跟随')
    assert(board(deep, '背板')['y0'] == 332.0, '改深后背板前移错误')
    assert(board(deep, '右侧板')['y1'] == 350.0, '改深后侧板未跟随')
    results << 'PASS depth'

    # 4) 各列结构不一致时不应生成模板（避免误复制）
    uneven = BOARDS.map(&:dup)
    uneven.find { |item| item['name'] == '格子薄板' }['z0'] = 2000.0
    assert(Sulinecad::CaseTemplate.build(uneven, { 'x' => X3, 'z' => Z }).nil?,
           '各列结构不一致时仍生成了模板')
    results << 'PASS uniform-guard'

    results.join(' | ')
  end

  def self.settings(depth)
    { 'board_thickness_mm' => 18.0, 'depth_mm' => depth, 'name_prefix' => '柜体-',
      'thin_panel_material' => '浅灰', 'body_material' => 'default' }
  end

  def self.columns_of(boards)
    boards.count { |item| item['name'] == '格子薄板' }
  end

  def self.board(boards, name)
    boards.find { |item| item['name'] == name }
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_case_template_test_result = CaseTemplateTest.run
