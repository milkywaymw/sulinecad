# frozen_string_literal: true

# 离线结构分析：读取 DXF 正立面线框，输出结构理解报告。
#
#   ruby tools/analyze_dxf.rb path/to/plan.dxf
#   ruby tools/analyze_dxf.rb path/to/plan.dxf --json > report.json
#
# 纯数据，不需要 SketchUp，也不改模型。用于验证结构理解引擎在 Golden Test 上
# 的识别结果（板件 / 拼接 / 正面区域 / 开放空间 / 歧义项）。

require 'json'

root = File.expand_path('..', __dir__) + '/'
load root + 'lib/structural_analyzer.rb'

path = ARGV.find { |arg| !arg.start_with?('--') }
if path.nil?
  warn '用法：ruby tools/analyze_dxf.rb path/to/plan.dxf [--json]'
  exit 1
end

segments = Sulinecad::StructuralAnalyzer.parse_dxf_file(path)
report = Sulinecad::StructuralAnalyzer.analyze(segments)

if ARGV.include?('--json')
  puts JSON.pretty_generate(report)
else
  puts "来源：#{path}"
  puts Sulinecad::StructuralAnalyzer.summary(report)
end
