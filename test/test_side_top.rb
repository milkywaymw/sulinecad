# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_side_top.rb'; $su_side_top_test_result
#
# 验证「侧板通高按左右分别判断」：
#   - 某侧侧边线画到柜顶 → 该侧通到柜顶，顶横板/前饰条在该侧收进内边。
#   - 侧边线止于顶横板下沿的一侧 → 侧板止于顶横板下沿，顶横板通到外框。
#   - 两侧都画到柜顶 → 两侧都通高，顶横板两侧都收进。
#
# 注意宽边框（宽于板厚）：v1.40.2 起前饰条保持通顶，后层结构侧板在
# 被贯穿横线分段时止于顶横板下沿（组件-20261202-225119 纠正）。
# 所以「通高」看前饰条，「结构板止于顶横板下沿」也要一起验证。
#
# 纯数据，不依赖模型里的样本。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb]
  .each { |file| load root + file }

module SulinecadSideTopTest
  MM = 25.4
  module_function

  def run
    both = build_case(both_full_segments)
    asym = build_case(asym_segments)
    begin
      check_both(both)
      check_asym(asym)
      'PASS both-sides-full | PASS one-side-full'
    ensure
      [both, asym].compact.each { |inst| cleanup(inst) }
    end
  end

  # 2000×2800，左右侧边线都画到 2800，顶横线只画在两侧板内边之间（50..1982）。
  def both_full_segments
    segs = rect(0, 0, 2000, 2800)
    segs.concat(v_split(50, 2800))
    segs.concat(v_split(1982, 2800))
    [533, 1016, 1499].each { |x| segs.concat(v_split(x, 2750)) }
    segs << h(2100, 0, 2000)
    segs << h(2750, 50, 1982)
    segs << h(600, 50, 533)
    segs
  end

  # 1600×2800，左侧边线画到 2800，右侧边线止于 2750；
  # 顶横线从左侧板内边画到外框右边（50..1600）。
  def asym_segments
    segs = rect(0, 0, 1600, 2800)
    segs.concat(v_split(50, 2800))
    segs.concat(v_split(1582, 2750))
    [433, 816, 1199].each { |x| segs.concat(v_split(x, 2750)) }
    segs << h(2100, 0, 1600)
    segs << h(2750, 50, 1600)
    segs
  end

  # 侧边线在 2100 处被通宽横线切开（和真实 CAD 一样），上段通到 z1。
  def v_split(x, z1)
    [v(x, 0, 2100), v(x, 2100, z1)].select { |seg| seg[0][1] < seg[1][1] }
  end

  def check_both(inst)
    boards = boards_of(inst)
    left = boards.select { |b| b.name == '左侧板' }
    right = boards.select { |b| b.name == '右侧板' }
    top = boards.find { |b| b.name == '前饰条' && z0_mm(b) >= 2749 }
    # 左侧 50mm 宽边框：前饰条通到柜顶，后层结构板止于顶横板下沿。
    raise '两侧都画到柜顶时，左侧前饰条应通到 2800' unless side_trim_max_z(boards, 0.0, 50.0) == 2800.0
    raise "左侧结构板应止于顶横板下沿 2750，实际 #{max_z_mm(left)}" unless max_z_mm(left) == 2750.0
    # 右侧 18mm 侧板本身就是结构板，通到柜顶。
    raise '两侧都画到柜顶时，右侧板应通到 2800' unless max_z_mm(right) == 2800.0
    raise '未找到顶部前饰条' unless top
    x0, x1 = x_range_mm(top)
    raise "顶部前饰条应收进两侧板内边 (50..1982)，实际 #{[x0, x1].inspect}" unless [x0, x1] == [50.0, 1982.0]
  end

  def check_asym(inst)
    boards = boards_of(inst)
    left = boards.select { |b| b.name == '左侧板' }
    right = boards.select { |b| b.name == '右侧板' }
    top = boards.find { |b| b.name == '前饰条' && z0_mm(b) >= 2749 }
    raise '左侧边线画到柜顶时，左侧前饰条应通到 2800' unless side_trim_max_z(boards, 0.0, 50.0) == 2800.0
    raise "左侧结构板应止于顶横板下沿 2750，实际 #{max_z_mm(left)}" unless max_z_mm(left) == 2750.0
    raise "右侧边线止于 2750 时，右侧板应止于 2750，实际 #{max_z_mm(right)}" unless max_z_mm(right) == 2750.0
    raise '未找到顶部前饰条' unless top
    x0, x1 = x_range_mm(top)
    raise "顶部前饰条应只在左侧收进 (50..1600)，实际 #{[x0, x1].inspect}" unless [x0, x1] == [50.0, 1600.0]
  end

  # 侧边宽边框拆出的前饰条（与顶部前饰条区分：X 范围是整条侧边）。
  def side_trim_max_z(boards, x0, x1)
    trims = boards.select { |b| b.name == '前饰条' && x_range_mm(b) == [x0, x1] }
    max_z_mm(trims)
  end

  def build_case(segments_mm)
    settings = Sulinecad::Settings.load.merge('depth_mm' => 402.0)
    tolerance = settings['tolerance_mm'].to_f / MM
    segments = segments_mm.map { |a, b| [[a[0] / MM, a[1] / MM], [b[0] / MM, b[1] / MM]] }
    faces = Sulinecad::LoopFinder.find_faces(segments, tolerance)
    Sulinecad::CabinetBuilder.build(faces, settings, [0.0, 0.0, 0.0], segments)
  end

  def boards_of(inst)
    inst.definition.entities.grep(Sketchup::Group)
  end

  def max_z_mm(boards)
    return nil if boards.empty?
    (boards.map { |b| b.bounds.max.z }.max * MM).round(1)
  end

  def z1_mm(board) = (board.bounds.max.z * MM).round(1)
  def z0_mm(board) = (board.bounds.min.z * MM).round(1)

  def x_range_mm(board)
    [board.bounds.min.x, board.bounds.max.x].map { |v| (v * MM).round(1) }
  end

  def cleanup(inst)
    model = Sketchup.active_model
    name = inst.definition.name
    inst.erase! rescue nil
    definition = model.definitions.find { |item| item.name == name }
    definition.erase! if definition && definition.instances.empty? rescue nil
  end

  def rect(x0, z0, x1, z1)
    [[[x0, z0], [x1, z0]], [[x1, z0], [x1, z1]],
     [[x1, z1], [x0, z1]], [[x0, z1], [x0, z0]]]
  end

  def h(z, x0, x1) = [[x0, z], [x1, z]]
  def v(x, z0, z1) = [[x, z0], [x, z1]]
end

$su_side_top_test_result = SulinecadSideTopTest.run
