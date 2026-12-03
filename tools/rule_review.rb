#!/usr/bin/env ruby
# frozen_string_literal: true

# 从 L2 学习结果里筛出高频候选，生成待审规则文件（候选默认停用）。
#
#   ruby tools/rule_review.rb
#   ruby tools/rule_review.rb --min-count 2
#   ruby tools/rule_review.rb <sulinecad_corrections.json>
#
# SketchUp 里执行 L2 导入 / 学习后也会自动生成同样的文件。

require 'json'
require_relative '../lib/settings'
require_relative '../lib/debug_log'
require_relative '../lib/rule_engine'

min_count = 3
paths = []
argv = ARGV.dup
until argv.empty?
  arg = argv.shift
  case arg
  when '--min-count'
    min_count = argv.shift.to_i
  else
    paths << arg
  end
end
path = paths.first || File.expand_path('../sulinecad_corrections.json', __dir__)
path = path.to_s.tr('\\', '/')
unless File.file?(path)
  warn "找不到 L2 样本文件：#{path}"
  exit 1
end

data = JSON.parse(File.read(path, encoding: 'UTF-8'))
learning = data.is_a?(Hash) ? data['learning'] : nil
if learning.nil?
  warn 'L2 尚未学习（没有 learning 字段）。'
  exit 1
end

result = Sulinecad::RuleEngine.auto_review(learning, min_count: min_count)
if result.nil?
  total = Array(learning['rules']).length
  puts "没有达到阈值的高频候选（阈值：≥#{min_count} 个样本、置信度 medium 以上）。"
  puts "当前共 #{total} 条候选，继续积累样本。"
  exit 0
end

puts "待审规则文件：#{result['path']}"
puts "达标 #{result['review']['qualified']} / #{result['review']['total']} 条（全部 enabled=false）"
result['rules'].each do |rule|
  name = rule.dig('board', 'name').to_s
  name = '(空名)' if name.empty?
  puts "  [#{rule['confidence']}] #{rule['id']} #{name} #{rule['fields'].keys.join(',')} ×#{rule['count']}"
end
puts
puts '人工确认后复制到 sulinecad_rules.json 并把 enabled 改成 true。'
