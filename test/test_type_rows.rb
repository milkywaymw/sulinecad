# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_type_rows.rb'; $su_type_rows_test_result
#
# 验证「柜类型模版」不会把局部层板线当成整行：
#   - 模板的 Z 断点数量相同，但新图某一行只在单列（非通宽）时，不套类型模版。
#   - 同一位置是通宽横线时，仍可套类型模版。
#
# 纯数据，不依赖模型里的样本。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/board_semantics.rb lib/loop_finder.rb
   lib/board_relations.rb lib/case_template.rb lib/case_library.rb]
  .each { |file| load root + file }

module SulinecadTypeRowsTest
  MM = 25.4
  module_function

  def run
    template = fake_case
    local = compatible?(template, local_row_segments)
    full = compatible?(template, full_row_segments)
    assert(local == false, '局部层板线不应套用类型模版')
    assert(full == true, '通宽横线应仍可套用类型模版')
    'PASS local-row-rejected | PASS full-row-accepted'
  end

  # 3 列、Z = [0, 600, 2100, 2750, 2800]，600/2100 都是通宽横线。
  def fake_case
    source = template_source_segments.map do |a, b|
      [[a[0] / MM, a[1] / MM], [b[0] / MM, b[1] / MM]]
    end
    {
      'template' => {
        'columns' => 3,
        'left_border' => 50.0,
        'right_border' => 18.0,
        'source_breakpoints' => Sulinecad::CaseLibrary.breakpoints_from_segments(source),
        'frame' => [],
        'column' => []
      },
      'column_signature' => Sulinecad::CaseLibrary.send(:column_signature_from_segments, source)
    }
  end

  def template_source_segments
    segs = []
    segs.concat(rect_segments(0, 0, 1500, 2800))
    segs << vertical(50, 0, 2800)
    segs << vertical(1482, 0, 2800)
    segs << horizontal(600, 0, 1500)
    segs << horizontal(2100, 0, 1500)
    segs << horizontal(2750, 50, 1482)
    segs << vertical(527.33, 0, 2800)
    segs << vertical(1004.67, 0, 2800)
    segs
  end

  # 4 列，Z = [0, 500, 2100, 2750, 2800]；500 只在第 1 列（50..537.5）。
  def local_row_segments
    segs = []
    segs.concat(rect_segments(0, 0, 2000, 2800))
    segs << vertical(50, 0, 2800)
    segs << vertical(537.5, 0, 2800)
    segs << vertical(1025, 0, 2800)
    segs << vertical(1512.5, 0, 2800)
    segs << horizontal(2100, 0, 2000)
    segs << horizontal(2750, 50, 2000)
    segs << horizontal(500, 50, 537.5)
    segs
  end

  # 同样的 4 列，但 600 是通宽横线。
  def full_row_segments
    segs = []
    segs.concat(rect_segments(0, 0, 2000, 2800))
    segs << vertical(50, 0, 2800)
    segs << vertical(537.5, 0, 2800)
    segs << vertical(1025, 0, 2800)
    segs << vertical(1512.5, 0, 2800)
    segs << horizontal(2100, 0, 2000)
    segs << horizontal(2750, 50, 2000)
    segs << horizontal(600, 0, 2000)
    segs
  end

  def compatible?(template, segments_mm)
    segments = segments_mm.map do |a, b|
      [[a[0] / MM, a[1] / MM], [b[0] / MM, b[1] / MM]]
    end
    Sulinecad::CaseLibrary.type_template_compatible?(template, segments)
  end

  def rect_segments(x0, z0, x1, z1)
    [
      [[x0, z0], [x1, z0]],
      [[x1, z0], [x1, z1]],
      [[x1, z1], [x0, z1]],
      [[x0, z1], [x0, z0]]
    ]
  end

  def horizontal(z, x0, x1) = [[x0, z], [x1, z]]
  def vertical(x, z0, z1) = [[x, z0], [x, z1]]

  def assert(condition, message)
    raise message unless condition
  end
end

$su_type_rows_test_result = SulinecadTypeRowsTest.run
