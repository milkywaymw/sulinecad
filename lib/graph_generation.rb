# frozen_string_literal: true

require_relative 'structural_analyzer'

module Sulinecad
  # 把结构分析的拼接结论翻译成生成端可执行的拆板指令（M3-1）。
  #
  # 纯数据：输入是 `StructuralAnalyzer.analyze` 的报告（毫米），输出仍是毫米；
  # `CabinetBuilder` 负责换算成英寸并落到几何。这样拆板规则可以单独测试，
  # 不依赖 SketchUp 模型。
  #
  # 只翻译两类目前能稳定定位的拼接：
  #   - 侧板上下拼接（`left_side_panel` / `right_side_panel`）：缝是水平线；
  #   - 顶板沿 X 拼接（`top_panel`）：缝是竖线，每段都按结构板生成。
  #
  # 其它拼接（层板、隔板）暂时只保留在分析报告里，不接管生成。
  module GraphGeneration
    # 与分析端一致：0.6mm 内视为同一条缝 / 同一个边界。
    TOL = 0.6

    class << self
      # report：StructuralAnalyzer 报告。
      # 返回：
      #   'side_splits' => { 'left' => [y_mm...], 'right' => [y_mm...] }（已排序去重）
      #   'top_parts'   => [{ 'x0','x1','y0','y1' }...] 或 nil
      #   'evidence'    => { 'side' => {...}, 'top' => {...} }
      def directives(report)
        boards = Array(report['boards']).each_with_object({}) do |board, out|
          out[board['id'].to_s] = board
        end
        side = { 'left' => [], 'right' => [] }
        side_evidence = {}
        top_parts = nil
        top_evidence = nil

        Array(report['assemblies']).each do |assembly|
          role = assembly['role'].to_s
          joints = Array(assembly['joints'])

          if %w[left_side_panel right_side_panel].include?(role)
            key = role.start_with?('left') ? 'left' : 'right'
            joints.each do |joint|
              next unless joint['axis'].to_s == 'y'

              position = joint['position'].to_f
              side[key] << position
              (side_evidence[key] ||= []) << {
                'position' => position,
                'handles' => Array(joint['handles']),
                'entity_ids' => Array(joint['entity_ids']),
                'parts' => Array(joint['parts']),
                'assembly' => assembly['role'].to_s
              }
            end
          elsif role == 'top_panel'
            parts = Array(assembly['parts']).filter_map { |id| boards[id.to_s] }
            next if parts.length < 2

            top_parts = parts.sort_by { |board| board['x0'] }.map do |board|
              {
                'x0' => board['x0'].to_f, 'x1' => board['x1'].to_f,
                'y0' => board['y0'].to_f, 'y1' => board['y1'].to_f
              }
            end
            top_evidence = {
              'joints' => joints.map do |joint|
                {
                  'position' => joint['position'].to_f,
                  'handles' => Array(joint['handles']),
                  'entity_ids' => Array(joint['entity_ids']),
                  'parts' => Array(joint['parts'])
                }
              end
            }
          end
        end

        side.each_value { |list| list.sort!.uniq! }
        {
          'side_splits' => side,
          'top_parts' => top_parts,
          'evidence' => { 'side' => side_evidence, 'top' => top_evidence }
        }
      end

      # 把拼接位置并进已有分段：已存在的边界（容差内）不重复切，
      # 避免同一块板被通宽线和拼接缝各拆一次。
      # base 每项是 [z0, z1]，返回按位置切分后的分段数组。
      def split_segments(base, positions, tol: TOL)
        result = Array(base).map { |z0, z1| [z0.to_f, z1.to_f] }
        return result if positions.nil? || positions.empty?

        Array(positions).map(&:to_f).uniq.each do |position|
          result = result.flat_map do |z0, z1|
            next [[z0, z1]] unless position > z0 + tol && position < z1 - tol

            [[z0, position], [position, z1]]
          end
        end
        result
      end

      # 去掉与已有边界重合的位置，返回真正新增的缝。
      def dedupe_positions(positions, existing, tol: TOL)
        known = Array(existing).map(&:to_f)
        Array(positions).map(&:to_f).reject do |position|
          known.any? { |value| (value - position).abs <= tol }
        end
      end
    end
  end
end
