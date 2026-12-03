#!/usr/bin/env ruby
# frozen_string_literal: true

# 诊断一个线框在案例库里的匹配过程：为什么命中 / 为什么没命中。
#
#   ruby tools/diagnose_match.rb <纠正报告.json>
#   ruby tools/diagnose_match.rb '<线框签名字符串>'
#
# 报告里取 source.signature 与 settings；签名字符串直接当签名用。
# 纯数据工具，不打开 SketchUp、不改动柜体。

require 'json'
require_relative '../lib/debug_log'
require_relative '../lib/case_library'

arg = ARGV.first
if arg.nil? || arg.to_s.strip.empty?
  warn '用法：ruby tools/diagnose_match.rb <纠正报告.json | 线框签名>'
  exit 1
end

input = arg.tr('\\', '/')
data = nil
signature = if File.file?(input)
              data = JSON.parse(File.read(input, encoding: 'UTF-8'))
              data.dig('source', 'signature') || data['signature']
            else
              arg
            end
if signature.to_s.strip.empty?
  warn '找不到线框签名（source.signature）'
  exit 1
end

cl = Sulinecad::CaseLibrary
segments = cl.send(:segments_from_signature, signature)
if segments.nil?
  warn '签名解析失败'
  exit 1
end

settings = {
  'depth_mm' => (data && data.dig('settings', 'depth_mm')) || 402.0,
  'board_thickness_mm' => (data && data.dig('settings', 'board_thickness_mm')) || 18.0
}
cabinet_type = data && data.dig('source', 'cabinet_type')
cabinet_type ||= data && data['cabinet_type']
hit = cl.find(segments, settings, cabinet_type)
trace = cl.match_trace

puts "线框签名：#{signature.to_s[0, 90]}…"
puts "列签名：#{cl.send(:column_signature_from_segments, segments).inspect}"
puts "柜型：#{cabinet_type.to_s.empty? ? '(未指定)' : cabinet_type}"
puts "设置：深 #{settings['depth_mm']}mm / 板厚 #{settings['board_thickness_mm']}mm"
puts
puts '匹配过程：'
Array(trace && trace['attempts']).each do |attempt|
  id = attempt['case_id']
  name = attempt['source_name'].to_s
  label = id ? "##{id} #{name}" : '-'
  puts format('  %-14s %-28s %s', attempt['stage'], label, attempt['reason'])
end
puts
if hit
  puts "命中：案例 ##{hit['id']} #{hit['source_name']}（#{hit['matched_by']}）"
else
  puts '结果：未命中案例，回退基础规则。'
  reasons = Array(trace && trace['attempts']).map { |a| a['reason'].to_s }
  if reasons.any? { |r| r.include?('column_signature') }
    puts '  → 列签名不符：Z 断点数 / 贯通横线 / 边框档位不同，属于结构变化。'
  elsif reasons.any? { |r| r.include?('no_case_for_type') }
    puts '  → 没有同柜型案例：先纠正一次并导入，之后同类就能复用。'
  elsif reasons.any? { |r| r.include?('no_exact_signature') }
    puts '  → 尺寸或断点改变：若结构没变，应走拓扑 / 列模板命中。'
  end
  puts '  处理方式：人工改好柜体 → 导出纠正报告 → ruby tools/import_corrections.rb --apply'
end
