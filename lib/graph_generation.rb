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
          'enclosure_regions' => enclosure_regions(report),
          'evidence' => { 'side' => side_evidence, 'top' => top_evidence }
        }
      end

      # 生成端可用的「空间边界」列表：每个正面 / 开放区域由哪四边的板件围成，
      # 哪些边只有 CAD 线而没有板（`board_missing`）。
      #
      # M3-2 先用它给承托板判断附上证据：补板 / 不补板都能在 trace 里查到对应
      # 空间、围合板件与 CAD 线段。开放格与门板几何可能相同，暂不用它反推门板。
      #
      # 只取 facades / openings；container（外框套内框）不是空间，跳过。
      def enclosure_regions(report)
        graph = report['graph']
        return [] unless graph.is_a?(Hash)

        sources = {}
        Array(report['facades']).each { |region| sources["f#{region['face']}"] = region }
        Array(report['openings']).each { |region| sources["o#{region['face']}"] = region }

        Array(graph['enclosures']).filter_map do |enclosure|
          source = sources[enclosure['region'].to_s]
          next if source.nil?

          sides = {}
          %w[left right bottom top].each do |side|
            entry = enclosure.dig('sides', side) || {}
            sides[side] = {
              'boards' => Array(entry['boards']).map(&:to_s),
              'handles' => Array(entry['handles']).map(&:to_s),
              'entity_ids' => Array(entry['entity_ids']).map(&:to_i)
            }
          end
          {
            'region' => enclosure['region'].to_s,
            'type' => enclosure['type'].to_s,
            'x0' => source['x0'].to_f, 'x1' => source['x1'].to_f,
            'y0' => source['y0'].to_f, 'y1' => source['y1'].to_f,
            'board_missing' => Array(enclosure['board_missing']).map(&:to_s),
            'missing' => Array(enclosure['missing']).map(&:to_s),
            'sides' => sides
          }
        end
      end

      # 某一侧是否已经有板。nil = 没有这条区域的信息，调用方回退旧逻辑。
      # true = 已有板（不用补承托板）；false = 只有线 / 空（需要补）。
      def board_on_side?(region, side)
        return nil if region.nil?

        !Array(region['board_missing']).include?(side.to_s)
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
