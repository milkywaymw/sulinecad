# frozen_string_literal: true

# 结构图 → 生成端拆板指令测试（纯数据，不需要模型）：
#   load '<项目目录>/test/test_graph_generation.rb'; $su_graph_generation_test_result
#
# 验证 M3-1 的翻译层：
#   - 侧板上下拼接 → 左右拆分位置；
#   - 顶板沿 X 拼接 → 每段真实范围；
#   - 与已有边界去重，同一块板不会被拆两次；
#   - 没有拼接时不产生任何指令（不能凭空拆板）。

root = File.expand_path('..', __dir__) + '/'
load root + 'lib/graph_generation.rb'

module GraphGenerationTest
  module_function

  def run
    results = []
    results << check_side_splits
    results << check_top_parts
    results << check_split_segments
    results << check_dedupe
    results << check_empty
    results.join(' | ')
  end

  # 右侧板 950..1000，缝只跨 50mm，两条缝 y=800 / 1400。
  def split_side_segments
    [
      [[0, 0], [1000, 0]], [[0, 2000], [1000, 2000]],
      [[0, 0], [0, 2000]], [[1000, 0], [1000, 2000]],
      [[950, 0], [950, 2000]],
      [[950, 800], [1000, 800]],
      [[950, 1400], [1000, 1400]]
    ]
  end

  # 顶板 0..2000 × 930..1000，竖缝 x=1000 只跨 70mm。
  def split_top_segments
    [
      [[0, 0], [2000, 0]], [[0, 1000], [2000, 1000]],
      [[0, 0], [0, 1000]], [[2000, 0], [2000, 1000]],
      [[0, 930], [2000, 930]],
      [[1000, 930], [1000, 1000]]
    ]
  end

  def check_side_splits
    report = Sulinecad::StructuralAnalyzer.analyze(split_side_segments)
    directives = Sulinecad::GraphGeneration.directives(report)
    left = directives.dig('side_splits', 'left')
    right = directives.dig('side_splits', 'right')
    assert(left.empty?, "左侧不应有拼接：#{left.inspect}")
    assert(right == [800.0, 1400.0], "右侧拼接位置错误：#{right.inspect}")
    assert(directives['top_parts'].nil?, '侧板拼接不应产生顶板分段')
    assert(!Array(directives.dig('evidence', 'side', 'right')).empty?, '拼接应保留证据')
    'PASS side-splits'
  end

  def check_top_parts
    report = Sulinecad::StructuralAnalyzer.analyze(split_top_segments)
    directives = Sulinecad::GraphGeneration.directives(report)
    parts = directives['top_parts']
    assert(parts.is_a?(Array) && parts.length == 2, "顶板应分成 2 段：#{parts.inspect}")
    assert(parts.map { |p| [p['x0'], p['x1']] } == [[0.0, 1000.0], [1000.0, 2000.0]],
           "顶板分段范围错误：#{parts.inspect}")
    assert(parts.all? { |p| (p['y0'] - 930.0).abs < 0.01 }, "顶板下沿错误：#{parts.inspect}")
    joints = Array(directives.dig('evidence', 'top', 'joints'))
    assert(joints.length == 1 && (joints[0]['position'] - 1000.0).abs < 0.01,
           "顶板拼接证据错误：#{joints.inspect}")
    'PASS top-parts'
  end

  def check_split_segments
    base = [[0.0, 2000.0]]
    split = Sulinecad::GraphGeneration.split_segments(base, [800.0, 1400.0])
    assert(split == [[0.0, 800.0], [800.0, 1400.0], [1400.0, 2000.0]],
           "分段错误：#{split.inspect}")

    # 已经是这些边界时不重复切。
    settled = [[0.0, 800.0], [800.0, 1400.0], [1400.0, 2000.0]]
    again = Sulinecad::GraphGeneration.split_segments(settled, [800.0, 1400.0])
    assert(again == settled, "重复边界不应再拆：#{again.inspect}")
    'PASS split-segments'
  end

  def check_dedupe
    extra = Sulinecad::GraphGeneration.dedupe_positions([800.0, 1400.0, 2000.0], [1400.0])
    assert(extra == [800.0, 2000.0], "去重结果错误：#{extra.inspect}")
    near = Sulinecad::GraphGeneration.dedupe_positions([1400.4], [1400.0])
    assert(near.empty?, '容差内的缝应视为已有边界')
    'PASS dedupe'
  end

  def check_empty
    report = Sulinecad::StructuralAnalyzer.analyze([
      [[0, 0], [1000, 0]], [[0, 2000], [1000, 2000]],
      [[0, 0], [0, 2000]], [[1000, 0], [1000, 2000]],
      [[950, 0], [950, 2000]]
    ])
    directives = Sulinecad::GraphGeneration.directives(report)
    assert(directives.dig('side_splits', 'left').empty? && directives.dig('side_splits', 'right').empty?,
           '无拼接时不应产生拆分指令')
    assert(directives['top_parts'].nil?, '无拼接时不应产生顶板分段')
    'PASS empty'
  end

  def assert(condition, message)
    raise message unless condition
  end
end

$su_graph_generation_test_result = GraphGenerationTest.run
