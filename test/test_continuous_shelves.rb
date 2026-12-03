# frozen_string_literal: true

# 连续层板（生成端）测试：纯数据，不需要 SketchUp。
#   ruby -e 'load "test/test_continuous_shelves.rb"; puts $su_continuous_shelves_test_result'
#
# 工艺口径：同层横板被竖隔板切段时是一块连续板。生成端在 local_strips
# 阶段把「同一 y 范围、中间正好隔一个板厚」的两段合并成一段。

root = File.expand_path('..', __dir__) + '/'
load root + 'lib/cabinet_builder.rb'

module ContinuousShelvesTest
  def self.run
    results = []
    builder = Sulinecad::CabinetBuilder
    thickness = 18.0
    tol = thickness * 0.5

    # 1) 中间隔一个板厚（竖隔板占位）→ 合并成一块
    divider = [
      { x0: 0.0, x1: 491.0, y0: 480.0, y1: 498.0 },
      { x0: 509.0, x1: 1000.0, y0: 480.0, y1: 498.0 }
    ]
    merged = builder.merge_continuous_strips(divider, thickness, tol)
    assert(merged.length == 1, "隔板切段应合并成 1 块，实际 #{merged.length}")
    assert(merged[0][:x0] == 0.0 && merged[0][:x1] == 1000.0,
           "合并后 x 范围错误：#{merged[0].inspect}")
    assert(merged[0][:y0] == 480.0 && merged[0][:y1] == 498.0, '合并后 y 范围不应变化')
    results << 'PASS divider-gap'

    # 1b) 零厚度分割线（两段直接相接）→ 也合并成一块
    zero_gap = [
      { x0: 0.0, x1: 491.0, y0: 480.0, y1: 498.0 },
      { x0: 491.0, x1: 1000.0, y0: 480.0, y1: 498.0 }
    ]
    zero_merged = builder.merge_continuous_strips(zero_gap, thickness, tol)
    assert(zero_merged.length == 1, "零厚度分割应合并成 1 块，实际 #{zero_merged.length}")
    assert(zero_merged[0][:x0] == 0.0 && zero_merged[0][:x1] == 1000.0,
           "零厚度分割合并后 x 范围错误：#{zero_merged[0].inspect}")
    results << 'PASS zero-gap'

    # 2) 间隔明显大于板厚 → 两块独立搁板，不能粘在一起
    apart = [
      { x0: 0.0, x1: 400.0, y0: 480.0, y1: 498.0 },
      { x0: 500.0, x1: 1000.0, y0: 480.0, y1: 498.0 }
    ]
    kept = builder.merge_continuous_strips(apart, thickness, tol)
    assert(kept.length == 2, "大间隔不应合并，实际 #{kept.length}")
    results << 'PASS big-gap'

    # 3) 同一 x 相邻但不同层 → 不能合并
    rows = [
      { x0: 0.0, x1: 491.0, y0: 480.0, y1: 498.0 },
      { x0: 509.0, x1: 1000.0, y0: 800.0, y1: 818.0 }
    ]
    assert(builder.merge_continuous_strips(rows, thickness, tol).length == 2,
           '不同层的横板不应合并')
    results << 'PASS different-rows'

    # 4) 三个开间、两块竖隔板 → 仍是一块连续板
    three = [
      { x0: 0.0, x1: 300.0, y0: 480.0, y1: 498.0 },
      { x0: 318.0, x1: 618.0, y0: 480.0, y1: 498.0 },
      { x0: 636.0, x1: 1000.0, y0: 480.0, y1: 498.0 }
    ]
    triple = builder.merge_continuous_strips(three, thickness, tol)
    assert(triple.length == 1, "两处隔板应合并成 1 块，实际 #{triple.length}")
    assert(triple[0][:x1] == 1000.0, '三开间合并后右端错误')
    results << 'PASS three-bays'

    # 5) 顺序保持不变：合并后的板落在链首位置
    ordered = [
      { x0: 0.0, x1: 300.0, y0: 480.0, y1: 498.0 },
      { x0: 318.0, x1: 618.0, y0: 480.0, y1: 498.0 },
      { x0: 0.0, x1: 1000.0, y0: 900.0, y1: 918.0 }
    ]
    mixed = builder.merge_continuous_strips(ordered, thickness, tol)
    assert(mixed.length == 2, '两组横板应各保留一块')
    assert(mixed[0][:y0] == 480.0 && mixed[1][:y0] == 900.0, '合并后顺序不应打乱')
    results << 'PASS order'

    # 6) 设置开关：默认开启，显式 false 关闭
    assert(builder.merge_shelves?({}) == true, '默认应开启连续板合并')
    assert(builder.merge_shelves?({ 'merge_continuous_shelves' => false }) == false,
           '显式 false 应关闭合并')
    assert(builder.merge_shelves?({ 'merge_continuous_shelves' => true }) == true,
           '显式 true 应开启合并')
    results << 'PASS setting'

    # 7) 单段 / 空输入直接返回
    single = [{ x0: 0.0, x1: 500.0, y0: 480.0, y1: 498.0 }]
    assert(builder.merge_continuous_strips(single, thickness, tol) == single, '单段应原样返回')
    assert(builder.merge_continuous_strips([], thickness, tol) == [], '空输入应原样返回')
    results << 'PASS passthrough'

    results.join(' | ')
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_continuous_shelves_test_result = ContinuousShelvesTest.run
