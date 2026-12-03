# frozen_string_literal: true

# LoopFinder 纯数据测试：不需要 SketchUp。
#   ruby -e 'load "test/test_loop_finder.rb"; puts $su_loop_finder_test_result'
#
# 重点覆盖「零长度原子边」：相邻 t 值因容差合并映射到同一顶点时，
# 不能生成 u == v 的边，否则半边遍历会丢面（Ruby 3.2.2 下尤其明显）。

root = File.expand_path('..', __dir__) + '/'
load root + 'lib/loop_finder.rb'

module LoopFinderTest
  TOL = 0.5

  def self.run
    results = []

    # 1) 单个矩形
    rect = [
      [[0, 0], [1000, 0]],
      [[1000, 0], [1000, 600]],
      [[1000, 600], [0, 600]],
      [[0, 600], [0, 0]]
    ]
    faces = Sulinecad::LoopFinder.find_faces(rect, TOL)
    assert(faces.length == 1, "矩形应得到 1 个面，实际 #{faces.length}")
    assert(area(faces[0]).round(1) == 600_000.0, "矩形面积错误：#{area(faces[0])}")
    results << 'PASS rectangle'

    # 2) 横线把矩形切成两层（端点落在竖边上，会产生重复 t）
    split = rect + [[[0, 300], [1000, 300]]]
    faces = Sulinecad::LoopFinder.find_faces(split, TOL)
    assert(faces.length == 2, "横线应切成 2 个面，实际 #{faces.length}")
    assert(faces.all? { |f| area(f).round(1) == 300_000.0 }, '切分后两个面面积应相等')
    results << 'PASS split-row'

    # 3) 薄板切段：18mm 竖隔板把层板切成两段（真实柜体尺寸）
    thin = [
      [[0, 0], [1000, 0]],
      [[0, 1000], [1000, 1000]],
      [[0, 0], [0, 1000]],
      [[1000, 0], [1000, 1000]],
      [[491, 0], [491, 1000]],
      [[509, 0], [509, 1000]],
      [[0, 480], [491, 480]],
      [[0, 498], [491, 498]],
      [[509, 480], [1000, 480]],
      [[509, 498], [1000, 498]]
    ]
    faces = Sulinecad::LoopFinder.find_faces(thin, TOL)
    assert(faces.length == 7, "薄板切段应得到 7 个面，实际 #{faces.length}")
    strips = faces.select { |f| span_y(f).round(1) == 18.0 && min_y(f).round(1) == 480.0 }
    assert(strips.length == 2, "应识别出两段 18mm 薄板，实际 #{strips.length}")
    left = strips.find { |f| min_x(f).round(1) == 0.0 }
    right = strips.find { |f| max_x(f).round(1) == 1000.0 }
    assert(left && left.map { |p| p[0].round(1) }.max == 491.0, '左段薄板 x 范围错误')
    assert(right && right.map { |p| p[0].round(1) }.min == 509.0, '右段薄板 x 范围错误')
    results << 'PASS thin-strips'

    # 4) T 型交点落在端点附近（容差内）：不能生成零长度边
    near = rect + [[[0.1, 0], [0.1, 300]]]
    faces = Sulinecad::LoopFinder.find_faces(near, TOL)
    assert(faces.length == 1, "端点附近的悬挂线不应破坏外框，实际 #{faces.length} 个面")
    results << 'PASS near-endpoint'

    # 5) 重复线段 / 零长度线段：跳过，不崩溃
    degenerate = rect + [
      [[0, 0], [1000, 0]],
      [[500, 300], [500, 300]]
    ]
    faces = Sulinecad::LoopFinder.find_faces(degenerate, TOL)
    assert(faces.length == 1, "重复线和零长度线不应影响结果，实际 #{faces.length}")
    results << 'PASS degenerate'

    results.join(' | ')
  end

  def self.min_x(face) = face.map { |p| p[0] }.min
  def self.max_x(face) = face.map { |p| p[0] }.max
  def self.min_y(face) = face.map { |p| p[1] }.min
  def self.span_y(face) = face.map { |p| p[1] }.max - min_y(face)

  def self.area(face)
    sum = 0.0
    face.each_with_index do |p, i|
      q = face[(i + 1) % face.length]
      sum += p[0] * q[1] - q[0] * p[1]
    end
    (sum / 2.0).abs
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_loop_finder_test_result = LoopFinderTest.run
