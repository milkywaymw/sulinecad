# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_graph_split.rb'; $su_graph_split_test_result
#
# 验证 M3-1：use_structural_graph 打开后，生成端按结构图的拼接结论拆板。
#   - 顶板沿 X 拼成两段（竖缝不是通高线）→ 生成两块结构顶板，而不是格子薄板；
#   - 侧板缝只跨侧板宽度（非通宽线）→ 开关打开前后逐板一致；
#   - 默认关闭时输出与旧版完全一致（金标准 001 逐板对比）。
#
# 纯数据，不依赖模型里的样本。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb]
  .each { |file| load root + file }

module SulinecadGraphSplitTest
  MM = 25.4
  module_function

  def run
    results = []
    results << check_top_split
    results << check_side_split
    results << check_golden_default
    results.join(' | ')
  end

  # 顶板 0..2000 × 930..1000，竖缝 x=1000 只跨 70mm。
  def check_top_split
    rows_off = build_rows(split_top_segments, false)
    rows_on = build_rows(split_top_segments, true)

    off_tops = rows_off.select { |row| row[5] >= 930.0 - 0.5 && row[6] <= 1000.0 + 0.5 && row[0] == '格子薄板' }
    assert(off_tops.length == 2, "关闭开关时应生成 2 块格子薄板，实际 #{off_tops.inspect}")
    off_struct = rows_off.select { |row| row[0] == '横向板' && row[5] >= 930.0 - 0.5 }
    assert(off_struct.empty?, "关闭开关时不应有顶结构板：#{off_struct.inspect}")

    tops = rows_on.select { |row| row[0] == '横向板' && (row[5] - 930.0).abs <= 0.5 }
    assert(tops.length == 2, "打开开关后应有 2 块拼接顶板，实际 #{tops.inspect}")
    assert(tops.map { |row| [row[1], row[2]] } == [[0.0, 1000.0], [1000.0, 2000.0]],
           "拼接顶板 X 范围错误：#{tops.inspect}")
    assert(tops.all? { |row| (row[6] - 948.0).abs <= 0.5 }, "拼接顶板厚度错误：#{tops.inspect}")
    assert(rows_on.none? { |row| row[0] == '格子薄板' && row[5] >= 930.0 - 0.5 },
           '顶带已生成结构板，不应再补格子薄板')
    'PASS top-split'
  end

  # 右侧板 950..1000，缝只跨 50mm，两条缝 y=800 / 1400。
  def check_side_split
    rows_off = build_rows(split_side_segments, false)
    rows_on = build_rows(split_side_segments, true)
    assert(rows_off == rows_on, "侧板拼接开关前后应一致：off=#{rows_off.inspect} on=#{rows_on.inspect}")

    right = rows_on.select { |row| row[0] == '右侧板' }
    assert(right.length == 3, "右侧板应分成 3 段，实际 #{right.inspect}")
    assert(right.map { |row| [row[5], row[6]] } == [[0.0, 800.0], [800.0, 1400.0], [1400.0, 2000.0]],
           "右侧板分段错误：#{right.inspect}")
    'PASS side-split'
  end

  # 金标准 001：开关打开后逐板与关闭一致。
  def check_golden_default
    rows_off = build_rows(golden_segments, false, depth: 600.0)
    rows_on = build_rows(golden_segments, true, depth: 600.0)
    assert(rows_off == rows_on, '金标准 001 开关前后出现差异')
    'PASS golden-default'
  end

  def split_top_segments
    [
      [[0, 0], [2000, 0]], [[0, 1000], [2000, 1000]],
      [[0, 0], [0, 1000]], [[2000, 0], [2000, 1000]],
      [[0, 930], [2000, 930]],
      [[1000, 930], [1000, 1000]]
    ]
  end

  def split_side_segments
    [
      [[0, 0], [1000, 0]], [[0, 2000], [1000, 2000]],
      [[0, 0], [0, 2000]], [[1000, 0], [1000, 2000]],
      [[950, 0], [950, 2000]],
      [[950, 800], [1000, 800]],
      [[950, 1400], [1000, 1400]]
    ]
  end

  # Golden Test 001：四开间衣柜 + 右侧三层开放格 + Y=2127 拼接侧板。
  def golden_segments
    [
      [2050.0, 2840.0, 2050.0, 0.0], [0.0, 2840.0, 0.0, 0.0],
      [2000.0, 2840.0, 2000.0, 2127.0], [2000.0, 2127.0, 2000.0, 0.0],
      [500.0, 2770.0, 500.0, 2127.0], [500.0, 2127.0, 500.0, 0.0],
      [1000.0, 2770.0, 1000.0, 2127.0], [1000.0, 2127.0, 1000.0, 0.0],
      [1500.0, 2770.0, 1500.0, 0.0], [0.0, 0.0, 2050.0, 0.0],
      [1500.0, 780.0, 2000.0, 780.0], [1500.0, 762.0, 2000.0, 762.0],
      [0.0, 2840.0, 2050.0, 2840.0], [0.0, 2770.0, 2000.0, 2770.0],
      [0.0, 2127.0, 2050.0, 2127.0], [1500.0, 1248.0, 2000.0, 1248.0],
      [1500.0, 1230.0, 2000.0, 1230.0], [1500.0, 1699.21, 2000.0, 1699.21],
      [1500.0, 1681.21, 2000.0, 1681.21]
    ].map { |a, b, c, d| [[a, b], [c, d]] }
  end

  def build_rows(segments_mm, graph_on, depth: 350.0)
    settings = Sulinecad::Settings.load.merge(
      'depth_mm' => depth,
      'use_structural_graph' => graph_on
    )
    segments = segments_mm.map do |a, b|
      [[a[0] / MM, a[1] / MM], [b[0] / MM, b[1] / MM]]
    end
    faces = Sulinecad::LoopFinder.find_faces(segments, settings['tolerance_mm'].to_f / MM)
    instance = Sulinecad::CabinetBuilder.build(faces, settings, [0.0, 0.0, 0.0], segments)
    raise '未生成柜体' if instance.nil?

    rows = instance.definition.entities.grep(Sketchup::Group).map { |group| row_of(group) }
    cleanup(instance)
    rows.sort_by { |row| [row[5], row[1]] }
  end

  def row_of(group)
    bounds = group.bounds
    [
      group.name.to_s,
      (bounds.min.x * MM).round(1), (bounds.max.x * MM).round(1),
      (bounds.min.y * MM).round(1), (bounds.max.y * MM).round(1),
      (bounds.min.z * MM).round(1), (bounds.max.z * MM).round(1)
    ]
  end

  def cleanup(instance)
    model = Sketchup.active_model
    name = instance.definition.name
    (instance.erase! rescue nil)
    definition = model.definitions.find { |item| item.name == name }
    (definition.erase! if definition && definition.instances.empty? rescue nil)
  end

  def assert(condition, message)
    raise message unless condition
  end
end

$su_graph_split_test_result = SulinecadGraphSplitTest.run
