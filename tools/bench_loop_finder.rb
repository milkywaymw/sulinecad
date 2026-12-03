# frozen_string_literal: true

# LoopFinder 性能基准：合成网格，不需要真实图纸，可安全提交。
#
#   ruby tools/bench_loop_finder.rb
#   ruby tools/bench_loop_finder.rb 200 200     # 自定义网格
#
# 输出每条线、闭合面数量与耗时，用来确认网格索引没有退化。

root = File.expand_path('..', __dir__) + '/'
load root + 'lib/loop_finder.rb'

# 生成 cols × rows 的方格网：竖线 + 横线，共 cols*(rows+1) + rows*(cols+1) 条边。
def grid_segments(cols, rows, cell)
  segments = []
  (0..cols).each do |i|
    x = i * cell
    (0...rows).each { |j| segments << [[x, j * cell], [x, (j + 1) * cell]] }
  end
  (0..rows).each do |j|
    y = j * cell
    (0...cols).each { |i| segments << [[i * cell, y], [(i + 1) * cell, y]] }
  end
  segments
end

sizes = if ARGV.length >= 2
          [[ARGV[0].to_i, ARGV[1].to_i]]
        else
          [[20, 20], [50, 50], [100, 100]]
        end

puts format('%-9s %-8s %-8s %-8s %s', 'grid', 'segments', 'faces', 'seconds', 'segments/s')
sizes.each do |cols, rows|
  segments = grid_segments(cols, rows, 100.0)
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  faces = Sulinecad::LoopFinder.find_faces(segments, 0.001)
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  rate = elapsed.positive? ? (segments.length / elapsed).round : 0
  puts format('%-9s %-8d %-8d %-8.3f %d',
              "#{cols}x#{rows}", segments.length, faces.length, elapsed, rate)
end
