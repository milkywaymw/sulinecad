#!/usr/bin/env ruby
# frozen_string_literal: true

# 规则候选的回归验证：对比两份「来源 → 板件清单」快照。
#
#   ruby tools/compare_regression.rb before.json after.json
#   ruby tools/compare_regression.rb before.json after.json --allow A_C4b97ded1.dwg
#
# 快照由 SketchUp 里的回归 dump 生成（同一模型、同一设置，改规则前后各跑一次）。
# 除 --allow 列出的来源外，任何来源的板件数量 / 坐标 / 名称变化都算退化，退出码 1。

require 'json'
require_relative '../lib/rule_validator'

def usage
  warn '用法：ruby tools/compare_regression.rb <before.json> <after.json> [--allow 来源1,来源2]'
  exit 2
end

args = ARGV.dup
allow = []
if (index = args.index('--allow'))
  allow = args[index + 1].to_s.split(',').map(&:strip).reject(&:empty?)
  args.slice!(index, 2)
end
usage if args.length < 2

before_path, after_path = args
[before_path, after_path].each do |path|
  unless File.file?(path.to_s)
    warn "找不到回归快照：#{path}"
    exit 2
  end
end

before = Sulinecad::RuleValidator.load_dump(before_path)
after = Sulinecad::RuleValidator.load_dump(after_path)
result = Sulinecad::RuleValidator.compare(before, after, allow: allow)
puts Sulinecad::RuleValidator.report(result)
exit(result.ok? ? 0 : 1)
