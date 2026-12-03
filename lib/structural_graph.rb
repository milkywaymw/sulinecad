# frozen_string_literal: true

module Sulinecad
  # 结构图 v0.1：把 StructuralAnalyzer 的板件 / 拼接 / 正面 / 开放空间
  # 连成一张可查询的关系图，回答「谁和谁相连、谁围住了哪个空间」。
  #
  # 纯数据，不依赖 SketchUp，也不改变任何板件坐标。它只消费
  # StructuralAnalyzer.analyze 的报告，额外接收归一化后的线段用于
  # 记录空间边界证据。
  #
  # 图结构：
  #   node  = board / facade / opening / assembly
  #   edge  = contact（板件接触）/ joint（拼接）/ bounds（区域边界）/
  #           member（拼接组件成员）/ inside（包含关系）
  #
  # 原则：几何线条不等于板件，闭合面不等于空间。图只表达「已识别对象之间」
  # 的关系；线条证据单独放在 evidence 里，不伪装成板件。
  module StructuralGraph
    SCHEMA_VERSION = 1
    TOLERANCE_MM = 0.5

    class << self
      # report：StructuralAnalyzer.analyze 的返回值（不含 graph 键）。
      # segments：归一化后的线段（symbol 键），用于给空间边界补充 Handle 证据。
      def build(report, segments: [])
        boards = Array(report['boards'])
        facades = Array(report['facades'])
        openings = Array(report['openings'])
        assemblies = Array(report['assemblies'])

        nodes = []
        board_nodes = build_board_nodes(boards)
        region_nodes = build_region_nodes(facades, openings)
        container_nodes = build_container_nodes(Array(report['containers']))
        assembly_nodes = build_assembly_nodes(assemblies)
        nodes.concat(board_nodes)
        nodes.concat(region_nodes)
        nodes.concat(container_nodes)
        nodes.concat(assembly_nodes)

        edges = []
        edges.concat(contact_edges(board_nodes))
        edges.concat(joint_edges(assemblies))
        edges.concat(member_edges(assemblies))
        edges.concat(inside_edges(region_nodes, board_nodes))
        edges.concat(container_inside_edges(container_nodes, region_nodes))
        line_index = build_line_index(segments)
        bounds, enclosures = enclosure_edges(region_nodes, board_nodes, line_index)
        edges.concat(bounds)
        edges.sort_by! { |edge| [edge['type'].to_s, edge['from'].to_s, edge['to'].to_s, edge['side'].to_s] }

        components = components_of(board_nodes, edges)
        graph = {
          'schema' => SCHEMA_VERSION,
          'nodes' => nodes,
          'edges' => edges,
          'components' => components,
          'enclosures' => enclosures,
          'warnings' => warnings(edges, enclosures)
        }
        graph['counts'] = graph_counts(graph)
        graph
      end

      # 与 id 直接相连的对象 id（默认所有边类型）。
      def neighbors(graph, id, types: nil)
        allowed = types && Array(types).map(&:to_s)
        Array(graph['edges']).each_with_object([]) do |edge, list|
          next if allowed && !allowed.include?(edge['type'].to_s)

          if edge['from'] == id
            list << edge['to']
          elsif edge['to'] == id
            list << edge['from']
          end
        end.uniq
      end

      def component_of(graph, id)
        Array(graph['components']).find { |component| Array(component['boards']).include?(id) }
      end

      def enclosure_of(graph, id)
        Array(graph['enclosures']).find { |enclosure| enclosure['region'] == id }
      end

      def node_of(graph, id)
        Array(graph['nodes']).find { |node| node['id'] == id }
      end

      def summary(graph)
        counts = graph['counts'] || {}
        nodes = counts['nodes'] || 0
        edges = counts['edges'] || 0
        format('结构图：节点 %d（板 %d / 正面 %d / 开放 %d / 容器 %d / 组件 %d）  关系 %d（接触 %d / 拼接 %d / 围合 %d）  连通块 %d（孤立 %d）  空间 %d（板件全包围 %d）',
               nodes, counts['boards'].to_i, counts['facades'].to_i,
               counts['openings'].to_i, counts['containers'].to_i,
               counts['assemblies'].to_i, edges,
               counts['contacts'].to_i, counts['joints'].to_i, counts['bounds'].to_i,
               counts['components'].to_i, counts['isolated_components'].to_i,
               counts['enclosures'].to_i, counts['board_complete_enclosures'].to_i)
      end

      private

      def build_board_nodes(boards)
        boards.each_with_index.map do |board, index|
          id = board['id'].to_s.empty? ? "b#{index + 1}" : board['id'].to_s
          {
            'id' => id,
            'type' => 'board',
            'subtype' => board['kind'].to_s,
            'orientation' => board['orientation'].to_s,
            'bbox' => bbox_of(board),
            'continuous' => board['continuous'] ? true : false,
            'evidence' => evidence(board)
          }
        end
      end

      def build_region_nodes(facades, openings)
        nodes = []
        facades.each do |region|
          id = "f#{region['face']}"
          nodes << {
            'id' => id,
            'type' => 'facade',
            'subtype' => region['role'].to_s.empty? ? 'facade' : region['role'].to_s,
            'certain' => region['certain'] ? true : false,
            'bbox' => bbox_of(region),
            'evidence' => evidence(region)
          }
        end
        openings.each do |region|
          id = "o#{region['face']}"
          nodes << {
            'id' => id,
            'type' => 'opening',
            'subtype' => 'open',
            'certain' => true,
            'bbox' => bbox_of(region),
            'evidence' => evidence(region)
          }
        end
        nodes
      end

      def build_container_nodes(containers)
        containers.map do |container|
          {
            'id' => "k#{container['face']}",
            'type' => 'container',
            'subtype' => 'frame',
            'bbox' => bbox_of(container),
            'evidence' => evidence(container)
          }
        end
      end

      def build_assembly_nodes(assemblies)
        assemblies.each_with_index.map do |assembly, index|
          {
            'id' => "a#{index + 1}",
            'type' => 'assembly',
            'subtype' => assembly['role'].to_s,
            'orientation' => assembly['orientation'].to_s,
            'parts' => Array(assembly['parts']).map(&:to_s),
            'evidence' => evidence(assembly)
          }
        end
      end

      # 板件接触：只有边贴边（或角相接）才算，宽松的重叠单独标出来。
      # 用 x 方向扫描线，避免对每块板都做全量比较。
      def contact_edges(board_nodes)
        nodes = board_nodes.sort_by { |node| [node['bbox']['x0'], node['bbox']['y0'], node['id']] }
        active = []
        edges = []
        nodes.each do |node|
          active.reject! { |other| node['bbox']['x0'] - other['bbox']['x1'] > TOLERANCE_MM }
          active.each do |other|
            contacts = contact_between(other, node)
            next if contacts.empty?

            edges << {
              'type' => 'contact',
              'from' => other['id'],
              'to' => node['id'],
              'kind' => contacts.any? { |c| c['axis'] == 'area' } ? 'overlap' : 'edge',
              'contacts' => contacts,
              'evidence' => { 'derived' => 'bbox' }
            }
          end
          active << node
        end
        edges
      end

      def contact_between(a, b)
        ab = a['bbox']
        bb = b['bbox']
        x_overlap = [ab['x1'], bb['x1']].min - [ab['x0'], bb['x0']].max
        y_overlap = [ab['y1'], bb['y1']].min - [ab['y0'], bb['y0']].max
        contacts = []
        if near?(ab['y1'], bb['y0']) && x_overlap > TOLERANCE_MM
          contacts << side_contact('y', ab['y1'], 'top', 'bottom')
        end
        if near?(ab['y0'], bb['y1']) && x_overlap > TOLERANCE_MM
          contacts << side_contact('y', ab['y0'], 'bottom', 'top')
        end
        if near?(ab['x1'], bb['x0']) && y_overlap > TOLERANCE_MM
          contacts << side_contact('x', ab['x1'], 'right', 'left')
        end
        if near?(ab['x0'], bb['x1']) && y_overlap > TOLERANCE_MM
          contacts << side_contact('x', ab['x0'], 'left', 'right')
        end
        if contacts.empty? && x_overlap > TOLERANCE_MM && y_overlap > TOLERANCE_MM
          contacts << side_contact('area', nil, 'overlap', 'overlap')
        end
        contacts
      end

      def side_contact(axis, position, from_side, to_side)
        {
          'axis' => axis,
          'position' => position.nil? ? nil : round(position),
          'from_side' => from_side,
          'to_side' => to_side
        }
      end

      def joint_edges(assemblies)
        edges = []
        assemblies.each_with_index do |assembly, index|
          Array(assembly['joints']).each do |joint|
            parts = Array(joint['parts'])
            next if parts.length < 2

            edges << {
              'type' => 'joint',
              'from' => parts[0].to_s,
              'to' => parts[1].to_s,
              'axis' => joint['axis'].to_s,
              'position' => round(joint['position']),
              'assembly' => "a#{index + 1}",
              'evidence' => evidence(joint)
            }
          end
        end
        edges
      end

      def member_edges(assemblies)
        assemblies.each_with_index.flat_map do |assembly, index|
          Array(assembly['parts']).map do |part|
            { 'type' => 'member', 'from' => "a#{index + 1}", 'to' => part.to_s }
          end
        end
      end

      # 空间 / 正面区域互相包含，或板件完全落在区域内部（悬空抽屉面、浮动层板）。
      # 这类关系不能当成边界，否则会把「包含」误算成「围合」。
      #
      # 区域按面积升序排列，只和「面积至少大 5%」的区域比较；等大的格子
      # （整图平面图）直接跳过。这样普通柜体立面能找出嵌套门板，
      # 大平面图也不会退化成 O(R²)。
      def inside_edges(region_nodes, board_nodes)
        edges = []
        regions = region_nodes.sort_by { |node| area_of(node['bbox']) }
        regions.each_with_index do |inner, index|
          first = first_larger_region(regions, area_of(inner['bbox']) * 1.05, index + 1)
          (first...regions.length).each do |k|
            outer = regions[k]
            next unless contains?(outer['bbox'], inner['bbox'])

            edges << { 'type' => 'inside', 'from' => outer['id'], 'to' => inner['id'], 'kind' => 'region' }
          end
        end
        region_nodes.each do |region|
          board_nodes.each do |board|
            next unless contains?(region['bbox'], board['bbox'])

            edges << { 'type' => 'inside', 'from' => region['id'], 'to' => board['id'], 'kind' => 'board' }
          end
        end
        edges
      end

      # 容器面（外框环面）包含的正面 / 开放区域：保留「谁套在谁里面」，
      # 但不把容器本身当成空间，也不重复算边界。
      def container_inside_edges(container_nodes, region_nodes)
        edges = []
        container_nodes.each do |container|
          region_nodes.each do |region|
            next unless contains?(container['bbox'], region['bbox'])

            edges << { 'type' => 'inside', 'from' => container['id'], 'to' => region['id'], 'kind' => 'container' }
          end
        end
        edges
      end

      def first_larger_region(regions, min_area, from)
        low = from
        high = regions.length
        while low < high
          middle = (low + high) / 2
          if area_of(regions[middle]['bbox']) < min_area
            low = middle + 1
          else
            high = middle
          end
        end
        low
      end

      # 空间边界：左侧 / 右侧 / 底 / 顶各有哪几块板、哪几条 CAD 线。
      # 线条证据是「图上确实画了这条边」，不代表它一定是一块板。
      def enclosure_edges(region_nodes, board_nodes, line_index)
        edges = []
        enclosures = []
        region_nodes.each do |region|
          bbox = region['bbox']
          sides = {}
          %w[left right bottom top].each do |side|
            board_ids = board_nodes.select { |board| bounds_side?(board['bbox'], bbox, side) }
                                   .map { |board| board['id'] }
            board_ids.each do |board_id|
              edges << { 'type' => 'bounds', 'from' => region['id'], 'to' => board_id, 'side' => side }
            end
            sides[side] = {
              'boards' => board_ids,
              'handles' => [],
              'entity_ids' => []
            }
            add_line_evidence(sides[side], bbox, side, line_index)
          end
          missing = sides.select { |_side, entry| entry['boards'].empty? && entry['handles'].empty? }.keys
          board_missing = sides.select { |_side, entry| entry['boards'].empty? }.keys
          enclosures << {
            'region' => region['id'],
            'type' => region['type'],
            'sides' => sides,
            'complete' => missing.empty?,
            'board_complete' => board_missing.empty?,
            'missing' => missing,
            'board_missing' => board_missing
          }
        end
        [edges, enclosures]
      end

      def bounds_side?(board, region, side)
        case side
        when 'left'
          near?(board['x1'], region['x0']) && overlap?(board['y0'], board['y1'], region['y0'], region['y1'])
        when 'right'
          near?(board['x0'], region['x1']) && overlap?(board['y0'], board['y1'], region['y0'], region['y1'])
        when 'bottom'
          near?(board['y1'], region['y0']) && overlap?(board['x0'], board['x1'], region['x0'], region['x1'])
        when 'top'
          near?(board['y0'], region['y1']) && overlap?(board['x0'], board['x1'], region['x0'], region['x1'])
        else
          false
        end
      end

      def add_line_evidence(side_entry, bbox, side, line_index)
        vertical = %w[left right].include?(side)
        coordinate = if vertical
                       side == 'left' ? bbox['x0'] : bbox['x1']
                     else
                       side == 'bottom' ? bbox['y0'] : bbox['y1']
                     end
        candidates = indexed_lines(line_index, vertical, coordinate)
        candidates.each do |segment|
          next unless segment_covers_side?(segment, bbox, side)

          handle = segment[:handle]
          side_entry['handles'] << handle.to_s unless handle.nil? || handle.to_s.empty?
          entity_id = segment[:entity_id]
          side_entry['entity_ids'] << entity_id.to_i unless entity_id.nil?
        end
        side_entry['handles'].uniq!
        side_entry['entity_ids'].uniq!
      end

      LINE_INDEX_CELL = 5.0

      def build_line_index(segments)
        index = { true => {}, false => {} }
        Array(segments).each do |segment|
          next unless segment.is_a?(Hash)

          x1 = segment[:x1].to_f
          x2 = segment[:x2].to_f
          y1 = segment[:y1].to_f
          y2 = segment[:y2].to_f
          if (x1 - x2).abs <= TOLERANCE_MM && (y1 - y2).abs > TOLERANCE_MM
            bucket = ((x1 + x2) / 2.0 / LINE_INDEX_CELL).floor
            (index[true][bucket] ||= []) << segment
          elsif (y1 - y2).abs <= TOLERANCE_MM && (x1 - x2).abs > TOLERANCE_MM
            bucket = ((y1 + y2) / 2.0 / LINE_INDEX_CELL).floor
            (index[false][bucket] ||= []) << segment
          end
        end
        index
      end

      def indexed_lines(line_index, vertical, coordinate)
        bucket = (coordinate.to_f / LINE_INDEX_CELL).floor
        ((bucket - 1)..(bucket + 1)).flat_map do |key|
          line_index[vertical][key] || []
        end
      end

      def segment_covers_side?(segment, bbox, side)
        return false unless segment.is_a?(Hash)

        if %w[left right].include?(side)
          x = side == 'left' ? bbox['x0'] : bbox['x1']
          return false unless near?(segment[:x1], x) && near?(segment[:x2], x)

          y0, y1 = [segment[:y1], segment[:y2]].minmax
          [y1, bbox['y1']].min - [y0, bbox['y0']].max > TOLERANCE_MM
        else
          y = side == 'bottom' ? bbox['y0'] : bbox['y1']
          return false unless near?(segment[:y1], y) && near?(segment[:y2], y)

          x0, x1 = [segment[:x1], segment[:x2]].minmax
          [x1, bbox['x1']].min - [x0, bbox['x0']].max > TOLERANCE_MM
        end
      end

      def components_of(board_nodes, edges)
        adjacency = Hash.new { |hash, key| hash[key] = [] }
        edges.each do |edge|
          next unless %w[contact joint].include?(edge['type'])

          adjacency[edge['from']] << edge['to']
          adjacency[edge['to']] << edge['from']
        end
        lookup = board_nodes.each_with_object({}) { |node, hash| hash[node['id']] = node }
        visited = {}
        components = []
        board_nodes.each do |node|
          next if visited[node['id']]

          queue = [node['id']]
          members = []
          until queue.empty?
            id = queue.shift
            next if visited[id]
            next unless lookup[id]

            visited[id] = true
            members << id
            adjacency[id].each { |other| queue << other unless visited[other] }
          end
          bbox = union_bbox(members.map { |id| lookup[id]['bbox'] })
          components << {
            'id' => "c#{components.length + 1}",
            'boards' => members,
            'size' => members.length,
            'isolated' => members.length == 1,
            'bbox' => bbox
          }
        end
        components
      end

      def warnings(edges, enclosures)
        list = []
        edges.select { |edge| edge['type'] == 'contact' && edge['kind'] == 'overlap' }.each do |edge|
          list << { 'kind' => 'board_overlap', 'boards' => [edge['from'], edge['to']] }
        end
        enclosures.reject { |enclosure| enclosure['complete'] }.each do |enclosure|
          list << {
            'kind' => 'incomplete_enclosure',
            'region' => enclosure['region'],
            'missing' => enclosure['missing']
          }
        end
        list
      end

      def graph_counts(graph)
        edges = Array(graph['edges'])
        enclosures = Array(graph['enclosures'])
        components = Array(graph['components'])
        {
          'nodes' => Array(graph['nodes']).length,
          'boards' => Array(graph['nodes']).count { |node| node['type'] == 'board' },
          'facades' => Array(graph['nodes']).count { |node| node['type'] == 'facade' },
          'openings' => Array(graph['nodes']).count { |node| node['type'] == 'opening' },
          'containers' => Array(graph['nodes']).count { |node| node['type'] == 'container' },
          'assemblies' => Array(graph['nodes']).count { |node| node['type'] == 'assembly' },
          'edges' => edges.length,
          'contacts' => edges.count { |edge| edge['type'] == 'contact' },
          'joints' => edges.count { |edge| edge['type'] == 'joint' },
          'bounds' => edges.count { |edge| edge['type'] == 'bounds' },
          'members' => edges.count { |edge| edge['type'] == 'member' },
          'inside' => edges.count { |edge| edge['type'] == 'inside' },
          'components' => components.length,
          'isolated_components' => components.count { |component| component['isolated'] },
          'enclosures' => enclosures.length,
          'complete_enclosures' => enclosures.count { |enclosure| enclosure['complete'] },
          'board_complete_enclosures' => enclosures.count { |enclosure| enclosure['board_complete'] }
        }
      end

      def contains?(outer, inner)
        outer['x0'] < inner['x0'] - TOLERANCE_MM &&
          outer['x1'] > inner['x1'] + TOLERANCE_MM &&
          outer['y0'] < inner['y0'] - TOLERANCE_MM &&
          outer['y1'] > inner['y1'] + TOLERANCE_MM
      end

      def area_of(bbox)
        [bbox['x1'] - bbox['x0'], 0.0].max * [bbox['y1'] - bbox['y0'], 0.0].max
      end

      def union_bbox(boxes)
        return nil if boxes.empty?

        {
          'x0' => round(boxes.map { |box| box['x0'] }.min),
          'x1' => round(boxes.map { |box| box['x1'] }.max),
          'y0' => round(boxes.map { |box| box['y0'] }.min),
          'y1' => round(boxes.map { |box| box['y1'] }.max)
        }
      end

      def bbox_of(item)
        {
          'x0' => round(item['x0']),
          'x1' => round(item['x1']),
          'y0' => round(item['y0']),
          'y1' => round(item['y1'])
        }
      end

      def evidence(item)
        {
          'handles' => Array(item['handles']).map(&:to_s),
          'entity_ids' => Array(item['entity_ids']).map(&:to_i)
        }
      end

      def overlap?(a0, a1, b0, b1)
        [a1, b1].min - [a0, b0].max > TOLERANCE_MM
      end

      def near?(a, b)
        (a.to_f - b.to_f).abs <= TOLERANCE_MM
      end

      def round(value)
        value.nil? ? nil : value.to_f.round(3)
      end
    end
  end
end
