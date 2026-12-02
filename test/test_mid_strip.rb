# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_mid_strip.rb'; $su_mid_strip_test_result
#
# 验证「通宽双横线」即使侧板被贯穿横线切成多段，也要生成中间横板：
#   - 酒柜 2026-12-02 纠正：980/998 通宽双线缺一块中间横板。
#   - 双横线本身就是一块板（厚度 = 板厚），不能因为 split_sides 被跳过。
#
# 纯数据，不依赖模型里的样本。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb]
  .each { |file| load root + file }

module SulinecadMidStripTest
  MM = 25.4
  module_function

  def run
    instance = build_case(wine_cabinet_segments)
    begin
      boards = instance.definition.entities.grep(Sketchup::Group)
      mids = boards.select { |b| b.name == '中间横板' }
      target = mids.find { |b| (z0_mm(b) - 980.0).abs < 0.5 && (z1_mm(b) - 998.0).abs < 0.5 }
      raise "未生成 980..998 中间横板，实际 #{mids.map { |b| [z0_mm(b), z1_mm(b)] }.inspect}" unless target
      x0, x1 = x_range_mm(target)
      y0, y1 = y_range_mm(target)
      raise "中间横板 x 范围错误：#{ [x0, x1].inspect }" unless [x0, x1] == [50.0, 1982.0]
      raise "中间横板 y 范围错误：#{ [y0, y1].inspect }" unless [y0, y1] == [0.0, 332.0]
      'PASS split-side-full-strip-board'
    ensure
      cleanup(instance)
    end
  end

  # 酒柜 2000×2400：底部 0..980 四列，980/998 通宽双线，中部 1498..2350 四列。
  # 左右侧边线在 980 处被双线切开（split_sides = true）。
  def wine_cabinet_segments
    segs = rect(-1000, -1200, 1000, 1200)
    segs << [[-950, 1200], [-950, -1200]]
    segs << [[982, -1200], [982, 1200]]
    segs << [[1000, -220], [-950, -220]]   # 980
    segs << [[982, -202], [-950, -202]]    # 998
    [-467, 16, 499].each { |x| segs << [[x, -1200], [x, -220]] }
    segs << [[982, 298], [-950, 298]]      # 1498
    segs << [[982, 1150], [-950, 1150]]    # 2350
    [-467, 16, 499].each { |x| segs << [[x, 298], [x, 1150]] }
    segs
  end

  def build_case(segments_mm)
    settings = Sulinecad::Settings.load.merge('depth_mm' => 350.0)
    tolerance = settings['tolerance_mm'].to_f / MM
    segments = segments_mm.map { |a, b| [[a[0] / MM, a[1] / MM], [b[0] / MM, b[1] / MM]] }
    faces = Sulinecad::LoopFinder.find_faces(segments, tolerance)
    Sulinecad::CabinetBuilder.build(faces, settings, [0.0, 0.0, 0.0], segments)
  end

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

$su_mid_strip_test_result = SulinecadMidStripTest.run
