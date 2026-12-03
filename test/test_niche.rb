# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_niche.rb'; $su_niche_test_result
#
# 验证开放格（无门开间）与门板行底部的补齐规则：
#   1. 门板行底部对着开放区 → 补一块承托板；通宽线做通宽结构板。
#   2. 局部线只做该行门板宽度，作为开放格的可见横板（见光板）。
#   3. 开放格与门板开间共用竖线 → 在门板一侧补 18mm 立板（见光板）。
#   4. 门板行底部已经压在已有横板上时，不再重复补板。
#
# 纯数据，不依赖模型里的样本。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb]
  .each { |file| load root + file }

module SulinecadNicheTest
  MM = 25.4
  module_function

  def run
    split = build_case(split_side_segments)
    niche = build_case(niche_segments)
    split_niche = build_case(split_niche_segments)
    stacked = build_case(stacked_segments)
    short = build_case(short_door_segments)
    begin
      check_split_door_bottom(split)
      check_niche(niche)
      check_split_niche(split_niche)
      check_no_duplicate(stacked)
      check_short_door(short)
      'PASS split-door-bottom | PASS niche-walls | PASS split-niche | PASS no-duplicate | PASS short-door-open-above'
    ensure
      [split, niche, split_niche, stacked, short].compact.each { |inst| cleanup(inst) }
    end
  end

  # 1. 侧板被 980 通宽线切成两段（split_sides）；1498 线以上是门板，
  #    998..1498 是开放区 → 补一块通宽结构板 50..1982 / 1498..1516。
  def check_split_door_bottom(inst)
    boards = boards_of(inst)
    board = boards.find do |b|
      b.name.to_s.empty? &&
        (z0_mm(b) - 1498.0).abs < 0.5 && (z1_mm(b) - 1516.0).abs < 0.5
    end
    raise "分段侧板未补 1498..1516 通宽板，实际 #{board_summary(boards)}" unless board
    raise "通宽板 x 范围错误：#{x_range_mm(board).inspect}" unless x_range_mm(board) == [50.0, 1982.0]
    raise "通宽板 y 范围错误：#{y_range_mm(board).inspect}" unless y_range_mm(board) == [18.0, 332.0]
  end

  # 2. 酒柜 2000×2400：右侧开放格 1016..1982 / 1516..1766，
  #    补左壁立板 998..1016 / 1516..2350 和顶横板 1016..1982 / 1766..1784。
  def check_niche(inst)
    boards = boards_of(inst)
    wall = boards.find do |b|
      b.name == '见光板' &&
        (z0_mm(b) - 1516.0).abs < 0.5 && (z1_mm(b) - 2350.0).abs < 0.5
    end
    raise "未补开放格左壁立板，实际 #{board_summary(boards)}" unless wall
    raise "左壁立板 x 范围错误：#{x_range_mm(wall).inspect}" unless x_range_mm(wall) == [998.0, 1016.0]
    raise "左壁立板 y 范围错误：#{y_range_mm(wall).inspect}" unless y_range_mm(wall) == [18.0, 332.0]

    shelf = boards.find do |b|
      b.name == '见光板' &&
        (z0_mm(b) - 1766.0).abs < 0.5 && (z1_mm(b) - 1784.0).abs < 0.5
    end
    raise '未补开放格顶横板' unless shelf
    raise "顶横板 x 范围错误：#{x_range_mm(shelf).inspect}" unless x_range_mm(shelf) == [1016.0, 1982.0]
    raise "顶横板 y 范围错误：#{y_range_mm(shelf).inspect}" unless y_range_mm(shelf) == [18.0, 332.0]

    base = boards.find do |b|
      b.name.to_s.empty? &&
        (z0_mm(b) - 1498.0).abs < 0.5 && (z1_mm(b) - 1516.0).abs < 0.5
    end
    raise '未补开放格底部通宽板' unless base
  end

  # 2b. 分段侧板（左侧板被 980 通宽线切开）下的同一酒柜：开放格
  #     1025..1982 / 1516..1766 不应补前层薄板，改为顶部 1766..1784 见光板，
  #     上方两列 1025..1503.5 / 1503.5..1982 补前层门板。
  def check_split_niche(inst)
    boards = boards_of(inst)
    niche = boards.find do |b|
      (z0_mm(b) - 1516.0).abs < 0.5 && (z1_mm(b) - 1766.0).abs < 0.5 &&
        x_range_mm(b) == [1025.0, 1982.0]
    end
    raise "分段侧板时开放格仍补了前层薄板：#{board_summary([niche])}" if niche

    shelf = boards.find do |b|
      b.name == '见光板' &&
        (z0_mm(b) - 1766.0).abs < 0.5 && (z1_mm(b) - 1784.0).abs < 0.5
    end
    raise '分段侧板时未补开放格顶横板' unless shelf
    raise "顶横板 x 范围错误：#{x_range_mm(shelf).inspect}" unless x_range_mm(shelf) == [1025.0, 1982.0]
    raise "顶横板 y 范围错误：#{y_range_mm(shelf).inspect}" unless y_range_mm(shelf) == [18.0, 332.0]

    wall = boards.find do |b|
      b.name == '见光板' &&
        x_range_mm(b) == [1007.0, 1025.0] &&
        (z0_mm(b) - 1516.0).abs < 0.5 && (z1_mm(b) - 2680.0).abs < 0.5
    end
    raise "开放格左壁立板错误：#{board_summary(boards.select { |b| b.name == '见光板' })}" unless wall

    [[1025.0, 1503.5], [1503.5, 1982.0]].each do |x0, x1|
      door = boards.find do |b|
        b.name.to_s.empty? && x_range_mm(b) == [x0, x1] &&
          (z0_mm(b) - 1766.0).abs < 0.5 && (z1_mm(b) - 2680.0).abs < 0.5
      end
      raise "上方门板缺失 #{x0}..#{x1}：#{board_summary(boards)}" unless door
    end
  end

  # 3. 门板行底部已经压在双线横板上（如 50..68），不再补 68..86 的承托板。
  def check_no_duplicate(inst)
    boards = boards_of(inst)
    extra = boards.select { |b| b.name.to_s.empty? }
    raise "门板行底部叠了多余板件：#{board_summary(extra)}" unless extra.empty?
  end

  # 4. 单条局部横线压在小门上沿、上方是开放搁板：
  #    不再把上方开间当门板，补一块 742..760 承托板；
  #    开放格与右侧门板列共用竖线 → 在门板一侧补 533..551 立板（18..2100）；
  #    顶部门板行下方是开放格 → 只在该列补 2100..2118 承托板。
  def check_short_door(inst)
    boards = boards_of(inst)
    upper = boards.find do |b|
      b.name == '格子薄板' && x_range_mm(b) == [50.0, 533.0] &&
        (z0_mm(b) - 760.0).abs < 0.5
    end
    raise "开放格上方仍然生成了门板：#{board_summary([upper])}" if upper

    door = boards.find do |b|
      b.name == '格子薄板' && x_range_mm(b) == [50.0, 533.0] &&
        (z0_mm(b) - 0.0).abs < 0.5 && (z1_mm(b) - 760.0).abs < 0.5
    end
    raise "未生成 0..760 的小门：#{board_summary(boards)}" unless door

    shelf = boards.find do |b|
      b.name.to_s.empty? &&
        (z0_mm(b) - 742.0).abs < 0.5 && (z1_mm(b) - 760.0).abs < 0.5
    end
    raise "未补 742..760 承托板：#{board_summary(boards)}" unless shelf
    raise "承托板 x 范围错误：#{x_range_mm(shelf).inspect}" unless x_range_mm(shelf) == [50.0, 533.0]

    mid_door = boards.find do |b|
      b.name == '格子薄板' && x_range_mm(b) == [50.0, 533.0] &&
        (z0_mm(b) - 1360.0).abs < 0.5
    end
    raise "开放区第二条单线仍生成了门板：#{board_summary([mid_door])}" if mid_door

    mid_board = boards.find do |b|
      (z0_mm(b) - 1342.0).abs < 0.5 || (z0_mm(b) - 1360.0).abs < 0.5
    end
    raise "开放区第二条单线仍生成了板件：#{board_summary([mid_board])}" if mid_board

    wall = boards.find do |b|
      b.name == '见光板' && x_range_mm(b) == [533.0, 551.0] &&
        (z0_mm(b) - 18.0).abs < 0.5 && (z1_mm(b) - 2100.0).abs < 0.5
    end
    raise "开放格未补 533..551 侧壁立板：#{board_summary(boards)}" unless wall

    top_shelf = boards.find do |b|
      b.name.to_s.empty? && x_range_mm(b) == [50.0, 533.0] &&
        (z0_mm(b) - 2100.0).abs < 0.5 && (z1_mm(b) - 2118.0).abs < 0.5
    end
    raise "顶部门板行下方未补 2100..2118 承托板：#{board_summary(boards)}" unless top_shelf
  end

  # 侧板被 980 通宽线切开的分段柜（和 test_mid_strip 相同的线框）。
  def split_side_segments
    segs = rect(-1000, -1200, 1000, 1200)
    segs << [[-950, 1200], [-950, -1200]]
    segs << [[982, -1200], [982, 1200]]
    segs << [[1000, -220], [-950, -220]]   # 980，画到外框右边，切段右侧板
    segs << [[982, -202], [-950, -202]]    # 998
    [-467, 16, 499].each { |x| segs << [[x, -1200], [x, -220]] }
    segs << [[982, 298], [-950, 298]]      # 1498
    segs << [[982, 1150], [-950, 1150]]    # 2350
    [-467, 16, 499].each { |x| segs << [[x, 298], [x, 1150]] }
    segs
  end

  # 2000×2800：左侧一列 0..760 是小门，760..2100 是开放搁板
  # （两条单线 760 / 1360，只有 760 是小门上沿）。
  def short_door_segments
    segs = rect(-1000, -1400, 1000, 1400)
    segs << [[-950, 700], [-950, -1400]]
    segs << [[-950, 1400], [-950, 700]]
    segs << [[982, 700], [982, -1400]]
    segs << [[982, 1350], [982, 700]]
    segs << [[1000, 700], [-1000, 700]]     # 2100 通宽线（切分段侧板）
    segs << [[1000, 1350], [-950, 1350]]    # 2750 顶横线
    [-467, 16, 499].each { |x| segs << [[x, 700], [x, -1400]] }
    [-467, 16, 499].each { |x| segs << [[x, 1350], [x, 700]] }
    segs << [[-467, -640], [-950, -640]]    # 760 单条局部横线（小门上沿）
    segs << [[-467, -40], [-950, -40]]      # 1360 单条局部横线（开放区搁板）
    segs
  end

  # 酒柜 2000×2400：右侧 1016..1982 / 1516..1766 是开放格。
  def niche_segments
    segs = rect(-1000, -1200, 1000, 1200)
    segs << [[-950, 1200], [-950, -1200]]
    segs << [[982, -1200], [982, 1200]]
    segs << [[982, -220], [-950, -220]]    # 980（未切侧板）
    segs << [[982, -202], [-950, -202]]    # 998
    [-467, 16, 499].each { |x| segs << [[x, -1200], [x, -220]] }
    segs << [[982, 298], [-950, 298]]      # 1498
    segs << [[982, 1150], [-950, 1150]]    # 2350
    [-467, 16].each { |x| segs << [[x, 298], [x, 1150]] }
    segs << [[982, 316], [16, 316]]        # 1516（开放格底）
    segs << [[982, 566], [16, 566]]        # 1766（开放格顶）
    segs << [[499, 566], [499, 1150]]
    segs
  end

  # 酒柜 2000×2730：左侧板被 980 通宽线切成两段（split_sides），
  # 右侧 1025..1982 / 1516..1766 是开放格，上面两列是门板。
  # 线框取自 酒柜_2026-12-03-16-05-43#1。
  def split_niche_segments
    [
      [[-1000, -1365], [1000, -1365]], [[1000, -1365], [1000, 1365]],
      [[1000, 1365], [-1000, 1365]], [[-1000, 1365], [-1000, -1365]],
      [[982, -1365], [982, 1365]],
      [[-950, 1365], [-950, -1365]],
      [[982, 1315], [-950, 1315]],
      [[982, -385], [-1000, -385]],
      [[982, -367], [-950, -367]],
      [[982, 133], [-950, 133]],
      [[982, 151], [-950, 151]],
      [[982, 401], [25, 401]],
      [[-462.5, -1365], [-462.5, -385]],
      [[25, -1365], [25, -385]],
      [[512.5, -1365], [512.5, -385]],
      [[-462.5, 151], [-462.5, 1315]],
      [[25, 151], [25, 1315]],
      [[503.5, 401], [503.5, 1315]]
    ]
  end

  # 窄柜 350×1300：多排门板，每排底部都是双线横板，不应再叠承托板。
  def stacked_segments
    [
      [[0.0, 0.0], [350.0, 0.0]], [[350.0, 0.0], [350.0, 1300.0]],
      [[350.0, 1300.0], [0.0, 1300.0]], [[0.0, 1300.0], [0.0, 0.0]],
      [[50.0, 1300.0], [50.0, 0.0]], [[332.0, 0.0], [332.0, 1300.0]],
      [[332.0, 1250.0], [50.0, 1250.0]], [[50.0, 1232.0], [332.0, 1232.0]],
      [[332.0, 50.0], [50.0, 50.0]], [[332.0, 68.0], [50.0, 68.0]],
      [[332.0, 363.5], [50.0, 363.5]], [[332.0, 659.0], [50.0, 659.0]],
      [[332.0, 954.5], [50.0, 954.5]],
      [[50.0, 345.5], [332.0, 345.5]], [[50.0, 641.0], [332.0, 641.0]],
      [[50.0, 936.5], [332.0, 936.5]]
    ]
  end

  def build_case(segments_mm)
    settings = Sulinecad::Settings.load.merge('depth_mm' => 350.0)
    tolerance = settings['tolerance_mm'].to_f / MM
    segments = segments_mm.map { |a, b| [[a[0] / MM, a[1] / MM], [b[0] / MM, b[1] / MM]] }
    faces = Sulinecad::LoopFinder.find_faces(segments, tolerance)
    Sulinecad::CabinetBuilder.build(faces, settings, [0.0, 0.0, 0.0], segments)
  end

  def boards_of(inst) = inst.definition.entities.grep(Sketchup::Group)

  def board_summary(boards)
    boards.map { |b| [b.name, x_range_mm(b), y_range_mm(b), z_range_mm(b)] }.inspect
  end

  def z_range_mm(board) = [z0_mm(board), z1_mm(board)]
  def z0_mm(board) = (board.bounds.min.z * MM).round(1)
  def z1_mm(board) = (board.bounds.max.z * MM).round(1)

  def x_range_mm(board)
    [board.bounds.min.x, board.bounds.max.x].map { |v| (v * MM).round(1) }
  end

  def y_range_mm(board)
    [board.bounds.min.y, board.bounds.max.y].map { |v| (v * MM).round(1) }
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
end

$su_niche_test_result = SulinecadNicheTest.run
