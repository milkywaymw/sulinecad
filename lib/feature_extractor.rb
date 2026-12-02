# frozen_string_literal: true

module Sulinecad
  # 从 CAD 源线框提取可学习的特征（纯数据，不生成几何）。
  #
  # 特征供 L2 参数学习使用：每条横线记录相对外宽的跨度比例，
  # 结合案例里人工纠正后的板件，就能反推「通宽 vs 局部」的判断阈值。
  # 这样规则能按新图纸的尺寸重新判断，而不是回放同尺寸案例。
  module FeatureExtractor
    MM_PER_INCH = 25.4

    class << self
      # segments: [[p1, p2], ...]，SketchUp 内部单位（inch），XY 为立面。
      def extract(segments)
        return {} if segments.nil? || segments.empty?

        xs = segments.flat_map { |a, b| [a[0], b[0]] }
        ys = segments.flat_map { |a, b| [a[1], b[1]] }
        x0, x1 = xs.minmax
        y0, y1 = ys.minmax
        width_in = x1 - x0
        return {} if width_in <= 0

        {
          'width_mm' => (width_in * MM_PER_INCH).round(2),
          'height_mm' => ((y1 - y0) * MM_PER_INCH).round(2),
          'horizontal_lines' => horizontal_lines(segments, x0, y0, width_in)
        }
      end

      private

      def horizontal_lines(segments, origin_x, origin_y, width_in)
        segments.filter_map do |a, b|
          next unless (a[1] - b[1]).abs < 1e-6

          lx0, lx1 = [a[0], b[0]].minmax
          next if lx1 <= lx0

          {
            'x0' => ((lx0 - origin_x) * MM_PER_INCH).round(2),
            'x1' => ((lx1 - origin_x) * MM_PER_INCH).round(2),
            'y' => ((a[1] - origin_y) * MM_PER_INCH).round(2),
            'ratio' => ((lx1 - lx0) / width_in).round(4)
          }
        end.sort_by { |line| [line['y'], line['x0']] }
      end
    end
  end
end
