# frozen_string_literal: true

require_relative 'structural_analyzer'

module Sulinecad
  # 「结构分析结论 ↔ 生成板件」交叉验证。
  #
  # StructuralAnalyzer 说某侧板由几段拼成、缝在什么高度；CabinetBuilder 实际
  # 生成的侧板是几块、断在什么高度。两边必须一致，否则说明理解端和生成端
  # 对同一张图得出了不同结论。
  #
  # 纯数据模块：输入线段（mm）与板件清单（CaseLibrary.boards_from_entity 的
  # 哈希数组，mm），不依赖 SketchUp。
  #
  # 只比较「侧板拼接」这一个可判定结论：
  #   - 分析端每条侧板缝，生成端必须在同一高度断开；
  #   - 生成端每个侧板断点，分析端必须有一条对应拼接；
  #   - 分析端没识别出侧板时不比较断点（生成端可能补了图中未画的内边线）。
  # 宽边框拆「前饰条 + 结构板」会让同一侧出现多组不同 X 的板，断点按 X 分组后取并集。
  module StructureCrossCheck
    TOL = 0.6 # mm
    SIDE_ROLES = { left: 'left_side_panel', right: 'right_side_panel' }.freeze
    SIDE_NAMES = { left: /左.*侧板/, right: /右.*侧板/ }.freeze

    class << self
      # 返回 { ok:, sides:, issues:, analyzer_counts: }
      def check(segments_mm, boards, tol: TOL)
        report = StructuralAnalyzer.analyze(segments_mm)
        analyzer = analyzer_sides(report)
        generated = generated_sides(boards, tol: tol)
        issues = compare(analyzer, generated, tol: tol)

        {
          'ok' => issues.empty?,
          'sides' => { 'analyzer' => analyzer, 'generated' => generated },
          'issues' => issues,
          'analyzer_counts' => report['counts']
        }
      end

      # 分析端：每侧的板段数与拼接缝位置（mm，相对线框左下角）。
      # 只认 side_panel 角色；同层横板被竖板切成两段属于 panel_assembly，
      # 不代表侧板拼接，不能混进侧板检查。
      def analyzer_sides(report)
        sides = { 'left' => { 'parts' => 0, 'joints' => [] },
                  'right' => { 'parts' => 0, 'joints' => [] } }
        Array(report['boards']).each do |board|
          case board['kind']
          when 'left_side' then sides['left']['parts'] += 1
          when 'right_side' then sides['right']['parts'] += 1
          end
        end
        Array(report['assemblies']).each do |assembly|
          role = assembly['role'].to_s
          side = SIDE_ROLES.key(role)
          next unless side

          joints = Array(assembly['joints']).map { |joint| joint['position'].to_f }
          sides[side.to_s]['joints'] = (sides[side.to_s]['joints'] + joints).uniq.sort
        end
        sides
      end

      # 生成端：每侧的板件数、断点（上块 z0）与 X 范围。
      # 按 X 分组：宽边框拆 18mm 前饰条 + 18mm 结构板时，两组各自分段。
      def generated_sides(boards, tol: TOL)
        sides = {}
        SIDE_NAMES.each do |side, pattern|
          items = Array(boards).select { |board| board['name'].to_s.match?(pattern) }
          items = items.reject do |board|
            board['z1'].to_f - board['z0'].to_f <= tol # 生成器偶尔留下零高度板
          end
          groups = items.group_by do |board|
            [board['x0'].to_f.round(1), board['x1'].to_f.round(1)]
          end
          boundaries = groups.flat_map do |_range, group|
            sorted = group.sort_by { |board| board['z0'].to_f }
            sorted.each_cons(2).filter_map do |lower, upper|
              upper['z0'].to_f if (upper['z0'].to_f - lower['z1'].to_f).abs <= tol
            end
          end
          sides[side.to_s] = {
            'parts' => items.length,
            'groups' => groups.keys,
            'boundaries' => boundaries.uniq.sort,
            'x0' => items.empty? ? nil : items.map { |b| b['x0'].to_f }.min,
            'x1' => items.empty? ? nil : items.map { |b| b['x1'].to_f }.max
          }
        end
        sides
      end

      def compare(analyzer, generated, tol: TOL)
        issues = []
        %w[left right].each do |side|
          a = analyzer[side]
          g = generated[side]
          label = side == 'left' ? '左侧板' : '右侧板'

          # 分析端识别到侧板，生成端一块都没有：生成端漏板。
          if a['parts'].positive? && g['parts'].zero?
            issues << { 'side' => side, 'type' => 'side_missing',
                        'message' => "#{label}：分析 #{a['parts']} 段，生成 0 块" }
            next
          end

          # 分析端没识别出侧板时不比较断点：生成端可能补了图中未画的内边线。
          next if a['parts'].zero?

          a['joints'].each do |position|
            next if g['boundaries'].any? { |boundary| (boundary - position).abs <= tol }

            issues << { 'side' => side, 'type' => 'joint_not_generated',
                        'position' => position,
                        'message' => "#{label} 拼接 @ #{position.round(2)} 未在生成结果中断开" }
          end

          g['boundaries'].each do |boundary|
            next if a['joints'].any? { |position| (position - boundary).abs <= tol }

            issues << { 'side' => side, 'type' => 'split_not_analyzed',
                        'position' => boundary,
                        'message' => "#{label} 生成时在 #{boundary.round(2)} 断开，分析端没有对应拼接" }
          end
        end
        issues
      end

      def report(result)
        lines = []
        if result['ok']
          lines << '交叉验证通过：分析结论与生成板件一致。'
        else
          lines << "交叉验证发现 #{result['issues'].length} 处不一致："
        end
        %w[left right].each do |side|
          a = result['sides']['analyzer'][side]
          g = result['sides']['generated'][side]
          name = side == 'left' ? '左侧板' : '右侧板'
          lines << format('  %-4s 分析 %d 段 / 生成 %d 块；分析缝 %s；生成断点 %s',
                          name, a['parts'], g['parts'],
                          a['joints'].map { |v| v.round(1) }.inspect,
                          g['boundaries'].map { |v| v.round(1) }.inspect)
        end
        result['issues'].each { |issue| lines << "  ! #{issue['message']}" }
        lines.join("\n")
      end
    end
  end
end
