#!/usr/bin/env ruby
# frozen_string_literal: true

# 离线分析一份纠正报告：
#   ruby tools/analyze_correction.rb <report.json>
#
# 输出方向判定、差异分类（参数 / 外观 / 结构）和结构性规则候选，
# 不依赖 SketchUp，方便在提交前快速判断「这次纠正到底改了什么」。

require 'json'
require_relative '../lib/correction_analyzer'

path = ARGV[0]
if path.nil? || path.empty?
  warn 'usage: ruby tools/analyze_correction.rb <report.json>'
  exit 1
end
unless File.file?(path)
  warn "找不到报告：#{path}"
  exit 1
end

report = JSON.parse(File.read(path, encoding: 'UTF-8'))
analysis = Sulinecad::CorrectionAnalyzer.analyze(report)
direction = report.dig('analysis', 'direction') || {}

puts "报告：#{File.basename(path)}"
puts "版本：#{report['version']}"
puts "源线框：#{report.dig('source', 'name')}"
puts "方向：#{direction['status'] || '未记录'}"
puts "  #{direction['evidence']}" if direction['evidence']
puts "  置信度：#{direction['confidence']}" unless direction['confidence'].nil?
puts "  警告：#{direction['warning']}" if direction['warning']
puts
puts "差异分类：#{Sulinecad::CorrectionAnalyzer.summarize(analysis)}"
puts

if analysis[:parameter].any?
  puts "参数差异（柜深，不应写成规则）：#{analysis[:parameter].length} 条"
end
if analysis[:cosmetic].any?
  names = analysis[:cosmetic].map { |entry| entry[:name] }.uniq
  puts "外观差异（改名 / 换材质）：#{names.join('、')}"
end
if analysis[:parameter].any? || analysis[:cosmetic].any?
  puts
end

if analysis[:rule_candidates].empty?
  puts '没有结构性规则候选（只有参数 / 外观差异）。'
else
  puts '结构性规则候选：'
  analysis[:rule_candidates].each { |candidate| puts "  - #{candidate[:pattern]}" }
  puts
  puts '重复模式：'
  analysis[:patterns].sort_by { |_pattern, count| -count }.each do |pattern, count|
    puts "  #{count}x  #{pattern}"
  end
end
