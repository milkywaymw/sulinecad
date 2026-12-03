# frozen_string_literal: true

# 纯数据测试：列模板匹配对「边框尺寸稍微变化」的容忍度。
#   ruby test/test_case_match_tolerance.rb
#
# 场景：已纠正案例右端带 470mm，新图改成 487.5mm（其余结构相同），
# 仍应命中同一案例；18mm / 50mm 边框则不能混为一档。

require 'json'
require_relative '../lib/debug_log'
require_relative '../lib/case_library'

module CaseMatchToleranceTest
  # 酒柜线框（mm）：6 条 X 断点、6 条 Z 断点，右端带 487.5mm。
  X = [0.0, 50.0, 537.5, 1025.0, 1512.5, 2000.0].freeze
  Z = [0.0, 980.0, 998.0, 1498.0, 2680.0, 2730.0].freeze
  SEGMENTS_MM = [
    [[0, 0], [0, 2730]], [[0, 0], [2000, 0]],
    [[0, 980], [1512.5, 980]], [[0, 2730], [2000, 2730]],
    [[50, 0], [50, 2730]], [[50, 998], [1512.5, 998]],
    [[50, 1498], [1512.5, 1498]], [[50, 2680], [2000, 2680]],
    [[537.5, 0], [537.5, 980]], [[537.5, 1498], [537.5, 2680]],
    [[1025, 0], [1025, 980]], [[1025, 1498], [1025, 2680]],
    [[1512.5, 0], [1512.5, 2680]], [[2000, 0], [2000, 2730]]
  ].freeze

  def self.run
    results = []
    cl = Sulinecad::CaseLibrary
    assert(cl.send(:border_bucket, 18.0) == 't', '18mm 应归为结构板厚档')
    assert(cl.send(:border_bucket, 50.0) == 'b', '50mm 应归为装饰端带档')
    assert(cl.send(:border_bucket, 470.0) == cl.send(:border_bucket, 487.5),
           '470 与 487.5mm 应归为同一宽端带档')
    assert(cl.send(:border_bucket, 50.0) != cl.send(:border_bucket, 18.0),
           '50mm 与 18mm 不能混档')
    results << 'PASS buckets'

    segments = SEGMENTS_MM.map do |a, b|
      [[a[0] / 25.4, a[1] / 25.4], [b[0] / 25.4, b[1] / 25.4]]
    end
    current = cl.send(:column_signature_from_segments, segments)
    assert(current == [6, [true] * 6, 'b', 'w5'], "新图列签名错误：#{current.inspect}")
    results << 'PASS signature'

    case9 = cl.load['cases'].find { |item| item['id'] == 9 }
    legacy = case9 || cl.load['cases'].find do |item|
      cl.send(:column_signature_of, item) == current
    end
    if legacy
      stored = legacy['column_signature'].inspect
      bucketed = cl.send(:column_signature_of, legacy)
      assert(bucketed == current, "案例未按档位重算：#{bucketed.inspect} / #{stored}")
      results << 'PASS legacy case'

      settings = { 'board_thickness_mm' => 18.0, 'depth_mm' => 350.0 }
      found = cl.send(:find_by_column_template, segments, settings)
      # 命中同一列签名的任一案例即可（案例库会随纠正增加，编号可能变化）。
      assert(found && cl.send(:column_signature_of, found) == current,
             "微调后的新图未命中同列模板案例：#{found && found['id']}")
      results << 'PASS tolerant match'
    else
      # 公开仓库不带真实案例库，集成部分跳过；档位与签名仍已验证。
      results << 'SKIP case-library (no cases file)'
    end

    results.join(' | ')
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_case_match_tolerance_test_result = CaseMatchToleranceTest.run
