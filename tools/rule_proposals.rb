#!/usr/bin/env ruby
# frozen_string_literal: true

# 把 L2 学习结果转成规则候选行（默认停用，需人工确认）。
#
#   ruby tools/rule_proposals.rb
#   ruby tools/rule_proposals.rb <sulinecad_corrections.json>
#
# 候选写到 cache_dir/rule_proposals_*.json，不会自动生效。

require 'json'
require_relative '../lib/settings'
require_relative '../lib/debug_log'
require_relative '../lib/rule_engine'

path = ARGV[0]
if path.nil? || path.empty?
  path = File.expand_path('../sulinecad_corrections.json', __dir__)
end
path = path.to_s.tr('\\', '/')
unless File.file?(path)
  warn "找不到 L2 样本文件：#{path}"
  exit 1
end

data = JSON.parse(File.read(path, encoding: 'UTF-8'))
learning = data.is_a?(Hash) ? data['learning'] : nil
if learning.nil?
  warn 'L2 尚未学习（没有 learning 字段）。请先在 SketchUp 里执行 L2 导入 / 学习。'
  exit 1
end

proposals = Sulinecad::RuleEngine.propose_from_learning(learning)
out = Sulinecad::RuleEngine.write_proposals(proposals)
puts "候选规则：#{out}"
puts
puts "样本 #{proposals['source']}，共 #{proposals['rules'].length} 条候选（全部 enabled=false）"
proposals['rules'].first(20).each do |rule|
  puts "  [#{rule['confidence']}] #{rule['id']} #{rule['board']['name'].empty? ? '(空名)' : rule['board']['name']} " \
       "#{rule['fields'].keys.join(',')} ×#{rule['count']}"
end
puts
puts '确认后再把需要的行复制到 sulinecad_rules.json 并把 enabled 改成 true。'
