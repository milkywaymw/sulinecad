# frozen_string_literal: true

# 结构图测试（纯数据，不需要模型）：
#   load '<项目目录>/test/test_structural_graph.rb'; $su_structural_graph_test_result
#
# 验证 StructuralGraph 把分析结果连成可查询的关系图：
#   - 板件接触 / 拼接 / 空间边界 / 拼接组件成员 / 包含关系；
#   - 连通块与孤立板件；
#   - 空间四边分别由哪些板、哪些 CAD 线围成；
#   - 门扇 / 开放空间 / 连续板的节点身份；
#   - 嵌套闭合面用 inside 表达，不重复算成边界。

root = File.expand_path('..', __dir__) + '/'
load root + 'lib/structural_analyzer.rb'

module StructuralGraphTest
  module_function

  def run
    results = []
    results << check_basic
    results << check_joint
    results << check_containment
    results << check_door
    results << check_continuous
    results << check_helpers
    results << check_golden
    results << check_empty
    results.join(' | ')
  end

  # 1000×2000 柜体：左右侧板 + 顶底 + 1 块 18mm 层板。
  def basic_segments
    [
      { handle: 'o1', x1: 0.0, y1: 0.0, x2: 1000.0, y2: 0.0 },
      { handle: 'o2', x1: 1000.0, y1: 0.0, x2: 1000.0, y2: 2000.0 },
      { handle: 'o3', x1: 1000.0, y1: 2000.0, x2: 0.0, y2: 2000.0 },
      { handle: 'o4', x1: 0.0, y1: 2000.0, x2: 0.0, y2: 0.0 },
      { handle: 'l1', x1: 18.0, y1: 18.0, x2: 18.0, y2: 1982.0 },
      { handle: 'r1', x1: 982.0, y1: 18.0, x2: 982.0, y2: 1982.0 },
      { handle: 't1', x1: 0.0, y1: 1982.0, x2: 1000.0, y2: 1982.0 },
      { handle: 'b1', x1: 0.0, y1: 18.0, x2: 1000.0, y2: 18.0 },
      { handle: 's1', x1: 18.0, y1: 991.0, x2: 982.0, y2: 991.0 },
      { handle: 's2', x1: 18.0, y1: 1009.0, x2: 982.0, y2: 1009.0 }
    ]
  end

  def check_basic
    report = Sulinecad::StructuralAnalyzer.analyze(basic_segments)
    graph = report['graph']
    assert(graph, '报告缺少 graph')
    counts = graph['counts']
    assert(counts['boards'] == 5, "板件节点应为 5：#{counts.inspect}")
    assert(counts['components'] == 1, "所有板件应连通成 1 块：#{graph['components'].inspect}")
    assert(counts['isolated_components'].zero?, '不应有孤立板件')
    assert(counts['contacts'].positive?, '缺少板件接触边')
    assert(counts['enclosures'] == 2, "两个开间应各有 1 个空间：#{counts['enclosures']}")

    graph['enclosures'].each do |enclosure|
      assert(enclosure['complete'], "空间 #{enclosure['region']} 边界不完整：#{enclosure['missing'].inspect}")
      assert(enclosure['board_complete'], "空间 #{enclosure['region']} 四边未都由板件包围：#{enclosure['board_missing'].inspect}")
      left = enclosure['sides']['left']
      assert(!left['boards'].empty?, '空间左侧缺少板件')
      assert(!left['handles'].empty?, '空间左侧缺少线段证据')
      assert(left['handles'].include?('l1'), "空间左侧 Handle 错误：#{left['handles'].inspect}")
    end

    component = graph['components'].first
    assert(component['size'] == 5, "连通块板件数错误：#{component['size']}")
    assert(component['bbox'] == { 'x0' => 0.0, 'x1' => 1000.0, 'y0' => 0.0, 'y1' => 2000.0 },
           "连通块包围盒错误：#{component['bbox'].inspect}")
    'PASS basic'
  end

  # 右侧板被两条横线分成三段：拼接组件 + 2 条拼接边 + 3 条成员边。
  def check_joint
    segments = [
      { handle: '1', x1: 0.0, y1: 0.0, x2: 1000.0, y2: 0.0 },
      { handle: '2', x1: 0.0, y1: 2000.0, x2: 1000.0, y2: 2000.0 },
      { handle: '3', x1: 0.0, y1: 0.0, x2: 0.0, y2: 2000.0 },
      { handle: '4', x1: 1000.0, y1: 0.0, x2: 1000.0, y2: 2000.0 },
      { handle: '5', x1: 950.0, y1: 0.0, x2: 950.0, y2: 2000.0 },
      { handle: '6', x1: 950.0, y1: 800.0, x2: 1000.0, y2: 800.0 },
      { handle: '7', x1: 950.0, y1: 1400.0, x2: 1000.0, y2: 1400.0 }
    ]
    report = Sulinecad::StructuralAnalyzer.analyze(segments)
    graph = report['graph']
    counts = graph['counts']
    assert(counts['joints'] == 2, "拼接边应为 2：#{counts['joints']}")
    assert(counts['members'] == 3, "拼接组件成员边应为 3：#{counts['members']}")
    assert(counts['assemblies'] == 1, '拼接组件节点应为 1')
    joints = graph['edges'].select { |edge| edge['type'] == 'joint' }
    assert(joints.map { |edge| edge['position'] }.sort == [800.0, 1400.0],
           "拼接位置错误：#{joints.inspect}")
    assert(joints.all? { |edge| edge['assembly'] == 'a1' }, '拼接边未指向拼接组件')
    assert(joints.all? { |edge| edge['evidence']['handles'].is_a?(Array) }, '拼接边缺少证据')

    enclosure = graph['enclosures'].first
    assert(enclosure, '缺少空间边界')
    assert(!enclosure['board_complete'], '右侧多段板应让 board_complete 为假')
    assert(enclosure['sides']['right']['boards'].length == 3,
           "空间右侧应列出 3 段板：#{enclosure['sides']['right'].inspect}")
    'PASS joint'
  end

  # 内嵌独立矩形：外层是容器面（不算正面区域），内层才是区域；
  # 用 inside 表达包含，不重复计面积、也不重复算成空间边界。
  def check_containment
    segments = [
      { handle: '1', x1: 0.0, y1: 0.0, x2: 1000.0, y2: 0.0 },
      { handle: '2', x1: 1000.0, y1: 0.0, x2: 1000.0, y2: 2000.0 },
      { handle: '3', x1: 1000.0, y1: 2000.0, x2: 0.0, y2: 2000.0 },
      { handle: '4', x1: 0.0, y1: 2000.0, x2: 0.0, y2: 0.0 },
      { handle: '5', x1: 200.0, y1: 500.0, x2: 800.0, y2: 500.0 },
      { handle: '6', x1: 800.0, y1: 500.0, x2: 800.0, y2: 1500.0 },
      { handle: '7', x1: 800.0, y1: 1500.0, x2: 200.0, y2: 1500.0 },
      { handle: '8', x1: 200.0, y1: 1500.0, x2: 200.0, y2: 500.0 }
    ]
    report = Sulinecad::StructuralAnalyzer.analyze(segments)
    assert(report['counts']['facades'] == 1, "容器面不应计入正面区域：#{report['counts'].inspect}")
    assert(report['counts']['containers'] == 1, "应识别 1 个容器面：#{report['counts'].inspect}")
    facade_area = report['facades'].sum { |facade| facade['width'] * facade['height'] }
    assert(facade_area <= 1000.0 * 2000.0, "区域面积超过外框：#{facade_area}")
    assert(report['containers'].first['area'].to_f > facade_area, '容器面应比内部区域大')

    graph = report['graph']
    inside = graph['edges'].select { |edge| edge['type'] == 'inside' }
    assert(inside.length == 1, "嵌套矩形应产生 1 条 inside 边：#{inside.inspect}")
    assert(inside.first['kind'] == 'container', '嵌套矩形的 inside 类型应为 container')
    outer = graph['nodes'].find { |node| node['id'] == inside.first['from'] }
    inner = graph['nodes'].find { |node| node['id'] == inside.first['to'] }
    assert(outer && inner, 'inside 边端点不存在')
    assert(outer['type'] == 'container' && inner['type'] == 'facade', "inside 端点类型错误：#{outer['type']} → #{inner['type']}")
    assert(outer['bbox']['x0'] == 0.0 && inner['bbox']['x0'] == 200.0, 'inside 方向错误')
    assert(graph['edges'].none? { |edge| edge['type'] == 'bounds' && edge['from'] == outer['id'] && edge['to'] == inner['id'] },
           '包含关系不应算成空间边界')

    # 关闭容器识别时回到旧行为：外层也当正面区域。
    legacy = Sulinecad::StructuralAnalyzer.analyze(segments, detect_containers: false)
    assert(legacy['counts']['facades'] == 2, "detect_containers:false 应回退到 2 个正面区域：#{legacy['counts'].inspect}")
    assert(legacy['counts']['containers'].zero?, '关闭后不应有容器面')
    'PASS containment'
  end

  # 图层门板：节点 subtype=door，certain=true。
  def check_door
    segments = [
      { handle: '1', layer: 'afu-门板', x1: 0.0, y1: 0.0, x2: 760.0, y2: 0.0 },
      { handle: '2', layer: 'afu-门板', x1: 760.0, y1: 0.0, x2: 760.0, y2: 397.0 },
      { handle: '3', layer: 'afu-门板', x1: 760.0, y1: 397.0, x2: 0.0, y2: 397.0 },
      { handle: '4', layer: 'afu-门板', x1: 0.0, y1: 397.0, x2: 0.0, y2: 0.0 }
    ]
    report = Sulinecad::StructuralAnalyzer.analyze(segments, depth_mm: 600)
    graph = report['graph']
    door = graph['nodes'].find { |node| node['type'] == 'facade' }
    assert(door, '缺少门扇节点')
    assert(door['subtype'] == 'door', "门扇 subtype 错误：#{door['subtype']}")
    assert(door['certain'] == true, '门扇应标记 certain')
    assert(graph['nodes'].none? { |node| node['type'] == 'board' }, '门扇不应同时生成板件节点')
    'PASS door'
  end

  # 被竖隔板切段的层板：图里是一块连续板，不产生拼接边。
  def check_continuous
    segments = [
      { handle: '1', x1: 0.0, y1: 0.0, x2: 1000.0, y2: 0.0 },
      { handle: '2', x1: 0.0, y1: 1000.0, x2: 1000.0, y2: 1000.0 },
      { handle: '3', x1: 0.0, y1: 0.0, x2: 0.0, y2: 1000.0 },
      { handle: '4', x1: 1000.0, y1: 0.0, x2: 1000.0, y2: 1000.0 },
      { handle: '5', x1: 491.0, y1: 0.0, x2: 491.0, y2: 1000.0 },
      { handle: '6', x1: 509.0, y1: 0.0, x2: 509.0, y2: 1000.0 },
      { handle: '7', x1: 0.0, y1: 480.0, x2: 491.0, y2: 480.0 },
      { handle: '8', x1: 0.0, y1: 498.0, x2: 491.0, y2: 498.0 },
      { handle: '9', x1: 509.0, y1: 480.0, x2: 1000.0, y2: 480.0 },
      { handle: '10', x1: 509.0, y1: 498.0, x2: 1000.0, y2: 498.0 }
    ]
    report = Sulinecad::StructuralAnalyzer.analyze(segments)
    graph = report['graph']
    shelf = graph['nodes'].find { |node| node['type'] == 'board' && node['subtype'] == 'shelf' }
    assert(shelf, '缺少连续层板节点')
    assert(shelf['continuous'] == true, '连续层板节点应标记 continuous')
    assert(graph['counts']['joints'].zero?, '连续层板不应产生拼接边')
    'PASS continuous'
  end

  def check_helpers
    report = Sulinecad::StructuralAnalyzer.analyze(basic_segments)
    graph = report['graph']
    board = graph['nodes'].find { |node| node['type'] == 'board' && node['subtype'] == 'left_side' }
    assert(board, '缺少左侧板节点')
    neighbors = Sulinecad::StructuralGraph.neighbors(graph, board['id'], types: ['contact'])
    assert(neighbors.length == 3, "左侧板应接触 3 块板：#{neighbors.inspect}")
    component = Sulinecad::StructuralGraph.component_of(graph, board['id'])
    assert(component && component['size'] == 5, 'component_of 结果错误')
    region = graph['nodes'].find { |node| %w[facade opening].include?(node['type']) }
    enclosure = Sulinecad::StructuralGraph.enclosure_of(graph, region['id'])
    assert(enclosure && enclosure['region'] == region['id'], 'enclosure_of 结果错误')
    assert(Sulinecad::StructuralGraph.node_of(graph, board['id']) == board, 'node_of 结果错误')
    summary = Sulinecad::StructuralGraph.summary(graph)
    assert(summary.include?('结构图'), "摘要缺少结构图：#{summary}")
    require 'json'
    restored = JSON.parse(JSON.generate(graph))
    assert(restored['counts']['boards'] == 5, '结构图不能完整 JSON 往返')
    'PASS helpers'
  end

  # Golden Test 001：四开间衣柜 + 拼接侧板。
  def check_golden
    golden = [
      ['61', 2050.0, 2840.0, 2050.0, 0.0], ['62', 0.0, 2840.0, 0.0, 0.0],
      ['63', 2000.0, 2840.0, 2000.0, 2127.0], ['64', 2000.0, 2127.0, 2000.0, 0.0],
      ['65', 500.0, 2770.0, 500.0, 2127.0], ['66', 500.0, 2127.0, 500.0, 0.0],
      ['67', 1000.0, 2770.0, 1000.0, 2127.0], ['68', 1000.0, 2127.0, 1000.0, 0.0],
      ['69', 1500.0, 2770.0, 1500.0, 0.0], ['6A', 0.0, 0.0, 2050.0, 0.0],
      ['6B', 1500.0, 780.0, 2000.0, 780.0], ['6C', 1500.0, 762.0, 2000.0, 762.0],
      ['6D', 0.0, 2840.0, 2050.0, 2840.0], ['6E', 0.0, 2770.0, 2000.0, 2770.0],
      ['6F', 0.0, 2127.0, 2050.0, 2127.0], ['70', 1500.0, 1248.0, 2000.0, 1248.0],
      ['71', 1500.0, 1230.0, 2000.0, 1230.0], ['72', 1500.0, 1699.21, 2000.0, 1699.21],
      ['73', 1500.0, 1681.21, 2000.0, 1681.21]
    ]
    segments = golden.map { |handle, x1, y1, x2, y2| { handle: handle, layer: '0', x1: x1, y1: y1, x2: x2, y2: y2 } }
    report = Sulinecad::StructuralAnalyzer.analyze(segments, depth_mm: 600)
    graph = report['graph']
    counts = graph['counts']
    assert(counts['boards'] == 6, "Golden 板件节点应为 6：#{counts['boards']}")
    assert(counts['openings'] == 3, "Golden 开放空间节点应为 3：#{counts['openings']}")
    assert(counts['joints'] == 1, "Golden 拼接边应为 1：#{counts['joints']}")
    assert(counts['components'] == 1, "Golden 板件应连通：#{graph['components'].inspect}")
    joint = graph['edges'].find { |edge| edge['type'] == 'joint' }
    assert(joint['position'] == 2127.0, "Golden 拼接位置错误：#{joint['position']}")
    assert(joint['evidence']['handles'].include?('6F'), 'Golden 拼接边缺少 6F 证据')
    'PASS golden'
  end

  def check_empty
    report = Sulinecad::StructuralAnalyzer.analyze([])
    graph = report['graph']
    assert(graph, '空输入也应返回空结构图')
    assert(graph['counts']['nodes'].zero?, '空输入不应有节点')
    assert(graph['counts']['edges'].zero?, '空输入不应有关系')
    assert(graph['warnings'].empty?, '空输入不应有警告')
    'PASS empty'
  end

  def assert(condition, message)
    raise message unless condition
  end
end

$su_structural_graph_test_result = StructuralGraphTest.run
