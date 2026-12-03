# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_upper_split.rb'; $su_upper_split_test_result
#
# 验证「局部单横线上方的开间被内部竖线分列」时，上半开间的薄板要按列拆开，
# 不能并成一整块跨过竖分隔（A_C58ec5a76：酒柜上部三列被并成一块）。
#
# 纯数据，不依赖模型里的样本。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb]
  .each { |file| load root + file }

module SulinecadUpperSplitTest
  MM = 25.4
  module_function

  def run
    instance = build_case(cabinet_segments)
    begin
      boards = instance.definition.entities.grep(Sketchup::Group)
      upper = boards.select do |b|
        b.material && b.material.display_name == '浅灰' &&
          (z0_mm(b) - 1766.0).abs < 0.5 && (z1_mm(b) - 2680.0).abs < 0.5
      end.sort_by { |b| b.bounds.min.x }
      ranges = upper.map { |b| x_range_mm(b) }
      expected = [[50.0, 537.5], [537.5, 1025.0], [1025.0, 1512.5]]
      raise "上部薄板未按列拆开：#{ranges.inspect}" unless ranges == expected
      shelf = boards.find do |b|
        (z0_mm(b) - 1766.0).abs < 0.5 && (z1_mm(b) - 1784.0).abs < 0.5 &&
          (y0_mm(b) - 18.0).abs < 0.5
      end
      raise '上部底沿承托板缺失' unless shelf
      # 开放格与右侧通高门共用竖线时，开放格一侧要有可见侧板。
      side = boards.find do |b|
        b.name == '见光板' &&
          (b.bounds.min.x * MM - 1512.5).abs < 0.5 &&
          (b.bounds.max.x * MM - 1530.5).abs < 0.5
      end
      raise '开放格侧板缺失' unless side
      unless (z0_mm(side) - 18.0).abs < 0.5 && (z1_mm(side) - 2680.0).abs < 0.5
        raise "开放格侧板高度错误：#{z0_mm(side)}..#{z1_mm(side)}"
      end
      # 侧板到背板前侧为止（理想组件 y 18..332，350 深），不压进背板。
      unless (y0_mm(side) - 18.0).abs < 0.5 && (y1_mm(side) - 332.0).abs < 0.5
        raise "开放格侧板深度错误：#{y0_mm(side)}..#{y1_mm(side)}"
      end
      'PASS upper-split-by-columns + open-bay-side'
    ensure
      cleanup(instance)
    end
  end

  # A_C58ec5a76 的酒柜线框：底部四列 + 中部局部横板 + 上部三列 + 右侧通高带。
  def cabinet_segments
    segs = rect(-1000, -1365, 1000, 1365)
    segs << [[-950, 1365], [-950, -1365]]
    segs << [[1000, 1315], [-950, 1315]]
    segs << [[512.5, -1365], [512.5, 1315]]
    segs << [[512.5, -385], [-1000, -385]]
    segs << [[512.5, -367], [-950, -367]]
    segs << [[512.5, 133], [-950, 133]]
    segs << [[512.5, 151], [-950, 151]]
    segs << [[512.5, 401], [-950, 401]]
    [-462.5, 25].each { |x| segs << [[x, -1365], [x, -385]] }
    [-462.5, 25].each { |x| segs << [[x, 401], [x, 1315]] }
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
  def y0_mm(board) = (board.bounds.min.y * MM).round(1)
  def y1_mm(board) = (board.bounds.max.y * MM).round(1)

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
end

$su_upper_split_test_result = SulinecadUpperSplitTest.run
