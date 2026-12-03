# frozen_string_literal: true

# 结构分析 ↔ 生成板件交叉验证的纯数据测试。
#   ruby -e 'load "test/test_structure_cross_check.rb"; puts $su_structure_cross_check_test_result'

require 'json'
require_relative '../lib/structure_cross_check'

module Sulinecad
  module StructureCrossCheckTest
    module_function

    GOLDEN_SEGMENTS = [
      { handle: '61', x1: 2050.0, y1: 2840.0, x2: 2050.0, y2: 0.0 },
      { handle: '62', x1: 0.0, y1: 2840.0, x2: 0.0, y2: 0.0 },
      { handle: '63', x1: 2000.0, y1: 2840.0, x2: 2000.0, y2: 2127.0 },
      { handle: '64', x1: 2000.0, y1: 2127.0, x2: 2000.0, y2: 0.0 },
      { handle: '65', x1: 500.0, y1: 2770.0, x2: 500.0, y2: 2127.0 },
      { handle: '66', x1: 500.0, y1: 2127.0, x2: 500.0, y2: 0.0 },
      { handle: '67', x1: 1000.0, y1: 2770.0, x2: 1000.0, y2: 2127.0 },
      { handle: '68', x1: 1000.0, y1: 2127.0, x2: 1000.0, y2: 0.0 },
      { handle: '69', x1: 1500.0, y1: 2770.0, x2: 1500.0, y2: 0.0 },
      { handle: '6A', x1: 0.0, y1: 0.0, x2: 2050.0, y2: 0.0 },
      { handle: '6B', x1: 1500.0, y1: 780.0, x2: 2000.0, y2: 780.0 },
      { handle: '6C', x1: 1500.0, y1: 762.0, x2: 2000.0, y2: 762.0 },
      { handle: '6D', x1: 0.0, y1: 2840.0, x2: 2050.0, y2: 2840.0 },
      { handle: '6E', x1: 0.0, y1: 2770.0, x2: 2000.0, y2: 2770.0 },
      { handle: '6F', x1: 0.0, y1: 2127.0, x2: 2050.0, y2: 2127.0 },
      { handle: '70', x1: 1500.0, y1: 1248.0, x2: 2000.0, y2: 1248.0 },
      { handle: '71', x1: 1500.0, y1: 1230.0, x2: 2000.0, y2: 1230.0 },
      { handle: '72', x1: 1500.0, y1: 1699.21, x2: 2000.0, y2: 1699.21 },
      { handle: '73', x1: 1500.0, y1: 1681.21, x2: 2000.0, y2: 1681.21 }
    ].freeze

    def segments
      GOLDEN_SEGMENTS.map do |seg|
        [[seg[:x1], seg[:y1]], [seg[:x2], seg[:y2]]]
      end
    end

    def board(name, z0, z1, x0, x1)
      { 'name' => name, 'z0' => z0, 'z1' => z1, 'x0' => x0, 'x1' => x1 }
    end

    def run
      results = []

      # 1) 与 Golden Test 001 的实际生成结果一致：右侧 2 块，断在 2127。
      consistent = [
        board('右侧板', 0.0, 2127.0, 2000.0, 2050.0),
        board('右侧板', 2127.0, 2770.0, 2000.0, 2050.0)
      ]
      ok = Sulinecad::StructureCrossCheck.check(segments, consistent)
      raise "应通过，实际 issues=#{ok['issues'].inspect}" unless ok['ok']

      results << 'PASS consistent'

      # 2) 生成端把侧板合并成一块：分析端有缝 → 必须报 joint_not_generated。
      merged = [board('右侧板', 0.0, 2770.0, 2000.0, 2050.0)]
      merged_result = Sulinecad::StructureCrossCheck.check(segments, merged)
      raise '合并侧板应判为不一致' if merged_result['ok']
      raise '应报 joint_not_generated' unless merged_result['issues'].any? { |i| i['type'] == 'joint_not_generated' }

      results << 'PASS merged-side'

      # 3) 生成端多断一次：分析端没有对应拼接 → split_not_analyzed。
      extra = [
        board('右侧板', 0.0, 1000.0, 2000.0, 2050.0),
        board('右侧板', 1000.0, 2127.0, 2000.0, 2050.0),
        board('右侧板', 2127.0, 2770.0, 2000.0, 2050.0)
      ]
      extra_result = Sulinecad::StructureCrossCheck.check(segments, extra)
      raise '多余断点应判为不一致' if extra_result['ok']
      raise '应报 split_not_analyzed' unless extra_result['issues'].any? { |i| i['type'] == 'split_not_analyzed' }

      results << 'PASS extra-split'

      # 4) 容差：0.4mm 的偏差视为同一断点。
      near = consistent.map(&:dup)
      near[1]['z0'] = 2127.4
      near[0]['z1'] = 2127.4
      near_result = Sulinecad::StructureCrossCheck.check(segments, near)
      raise "0.4mm 偏差应通过：#{near_result['issues'].inspect}" unless near_result['ok']

      results << 'PASS tolerance'

      # 5) 没有生成侧板：报侧板缺失，不重复报每条缝。
      empty = Sulinecad::StructureCrossCheck.check(segments, [])
      raise '空板件清单应报侧板缺失' if empty['ok']
      raise '应报 side_missing' unless empty['issues'].any? { |i| i['type'] == 'side_missing' }
      raise '不应重复报拼接缺失' if empty['issues'].any? { |i| i['type'] == 'joint_not_generated' }

      results << 'PASS empty'

      # 6) 同层横板被竖板切成两段（panel_assembly）不算侧板拼接。
      fake_report = {
        'boards' => [{ 'kind' => 'left_side' }, { 'kind' => 'right_side' }],
        'assemblies' => [{
          'role' => 'panel_assembly', 'parts' => %w[b4 b5],
          'joints' => [{ 'position' => 436.0 }]
        }]
      }
      fake_sides = Sulinecad::StructureCrossCheck.analyzer_sides(fake_report)
      raise 'panel_assembly 不应计入侧板缝' unless fake_sides['left']['joints'].empty? && fake_sides['right']['joints'].empty?

      results << 'PASS ignore-panel-assembly'

      # 7) 文本报告包含两侧统计。
      text = Sulinecad::StructureCrossCheck.report(merged_result)
      raise '报告缺少左侧板' unless text.include?('左侧板')
      raise '报告缺少右侧板' unless text.include?('右侧板')

      results << 'PASS report'

      results.join(' | ')
    end
  end
end

$su_structure_cross_check_test_result = Sulinecad::StructureCrossCheckTest.run
