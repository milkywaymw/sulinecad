# frozen_string_literal: true

# 结构理解引擎测试（纯数据，不需要模型）：
#   load '<项目目录>/test/test_structural_analyzer.rb'; $su_structural_analyzer_test_result
#
# Golden Test 001：四开间衣柜 + 右侧三层开放格 + 拼接侧板。
# 19 条原始 LINE → 17 个闭合面 → 6 块板（3 层板 / 1 顶板 / 2 侧板分段）
# → 8 个正面区域 → 3 个开放空间 → 1 处 Y=2127 拼接缝。
#
# 关键断言：右侧板是上下两块独立板件，不能合并成一块。

root = File.expand_path('..', __dir__) + '/'
load root + 'lib/structural_analyzer.rb'

module StructuralAnalyzerTest
  # Golden Test 001：左下角为原点的正立面毫米坐标（19 条 LINE）。
  GOLDEN = [
    ['61', 2050.0, 2840.0, 2050.0, 0.0],
    ['62', 0.0, 2840.0, 0.0, 0.0],
    ['63', 2000.0, 2840.0, 2000.0, 2127.0],
    ['64', 2000.0, 2127.0, 2000.0, 0.0],
    ['65', 500.0, 2770.0, 500.0, 2127.0],
    ['66', 500.0, 2127.0, 500.0, 0.0],
    ['67', 1000.0, 2770.0, 1000.0, 2127.0],
    ['68', 1000.0, 2127.0, 1000.0, 0.0],
    ['69', 1500.0, 2770.0, 1500.0, 0.0],
    ['6A', 0.0, 0.0, 2050.0, 0.0],
    ['6B', 1500.0, 780.0, 2000.0, 780.0],
    ['6C', 1500.0, 762.0, 2000.0, 762.0],
    ['6D', 0.0, 2840.0, 2050.0, 2840.0],
    ['6E', 0.0, 2770.0, 2000.0, 2770.0],
    ['6F', 0.0, 2127.0, 2050.0, 2127.0],
    ['70', 1500.0, 1248.0, 2000.0, 1248.0],
    ['71', 1500.0, 1230.0, 2000.0, 1230.0],
    ['72', 1500.0, 1699.21, 2000.0, 1699.21],
    ['73', 1500.0, 1681.21, 2000.0, 1681.21]
  ].freeze

  def self.run
    results = []
    segments = GOLDEN.map do |handle, x1, y1, x2, y2|
      { handle: handle, layer: '0', x1: x1, y1: y1, x2: x2, y2: y2 }
    end
    report = Sulinecad::StructuralAnalyzer.analyze(segments, depth_mm: 600)
    counts = report['counts']

    # 1) 原始线段全部读入
    assert(counts['segments'] == 19, "原始线段数应为 19，实际 #{counts['segments']}")
    results << 'PASS segments'

    # 2) 归一化后 17 个闭合面
    assert(counts['faces'] == 17, "闭合面应为 17，实际 #{counts['faces']}")
    results << 'PASS faces'

    # 3) 3 块 18mm 层板
    shelves = report['boards'].select { |b| b['kind'] == 'shelf' }
    assert(shelves.length == 3, "层板应为 3 块，实际 #{shelves.length}")
    assert(shelves.all? { |b| (b['thickness'] - 18.0).abs < 0.01 }, '层板厚度不是 18mm')
    assert(shelves.all? { |b| (b['width'] - 500.0).abs < 0.01 }, '层板宽度不是 500mm')
    results << 'PASS shelves'

    # 4) 1 块 2000 × 70mm 顶板
    tops = report['boards'].select { |b| b['kind'] == 'top' }
    assert(tops.length == 1, "顶板应为 1 块，实际 #{tops.length}")
    assert((tops[0]['width'] - 2000.0).abs < 0.01 && (tops[0]['height'] - 70.0).abs < 0.01,
           "顶板尺寸错误：#{tops[0]['width']} × #{tops[0]['height']}")
    results << 'PASS top'

    # 5) 右侧上、下两块独立板件（不是一块）
    sides = report['boards'].select { |b| b['kind'] == 'right_side' }
    assert(sides.length == 2, "右侧板应为 2 块，实际 #{sides.length}")
    assert((sides.map { |b| b['height'] }.sort - [713.0, 2127.0]).all? { |v| v.abs < 0.01 },
           "右侧板高度错误：#{sides.map { |b| b['height'] }.inspect}")
    results << 'PASS side-parts'

    # 6) 拼接位置 Y=2127
    assemblies = report['assemblies']
    assert(assemblies.length == 1, "拼接组件应为 1 个，实际 #{assemblies.length}")
    assembly = assemblies.first
    joint = assembly['joints'].first
    assert(assembly['role'] == 'right_side_panel', "拼接角色错误：#{assembly['role']}")
    assert(joint['type'] == 'edge_to_edge', "拼接类型错误：#{joint['type']}")
    assert((joint['position'] - 2127.0).abs < 0.01, "拼接位置错误：#{joint['position']}")
    results << 'PASS joint'

    # 7) 不把上下侧板合并成一块实体板
    assert(assembly['parts'].length == 2, '拼接组件应包含两块板')
    assert(!report['boards'].any? { |b| b['kind'] == 'right_side' && (b['height'] - 2840.0).abs < 0.01 },
           '上下侧板被错误合并成一块整板')
    results << 'PASS not-merged'

    # 8) 8 个正面面板区域
    assert(counts['facades'] == 8, "正面区域应为 8，实际 #{counts['facades']}")
    assert(report['facades'].any? { |f| (f['width'] - 500.0).abs < 0.01 && (f['height'] - 762.0).abs < 0.01 },
           '右下方 500×762 正面区域缺失')
    results << 'PASS facades'

    # 9) 3 个开放空间，净高 427.79 / 433.21 / 450
    openings = report['openings']
    assert(openings.length == 3, "开放空间应为 3，实际 #{openings.length}")
    heights = openings.map { |o| o['height'].round(2) }.sort
    expected = [427.79, 433.21, 450.0]
    assert(heights == expected, "开放空间净高错误：#{heights.inspect}")
    assert(openings.all? { |o| (o['width'] - 500.0).abs < 0.01 }, '开放空间宽度不是 500mm')
    results << 'PASS openings'

    # 10) 保留原始 LINE Handle 作为推理证据
    assert(report['boards'].all? { |b| !Array(b['handles']).empty? }, '板件缺少 Handle 证据')
    assert(report['facades'].all? { |f| !Array(f['handles']).empty? }, '正面区域缺少 Handle 证据')
    assert(joint['handles'].include?('6F'), "拼接缝未保留 6F：#{joint['handles'].inspect}")
    top = tops.first
    assert(top['handles'].include?('6E'), "顶板未保留 6E：#{top['handles'].inspect}")
    results << 'PASS handles'

    # 11) 反例：没有拼接缝时不能凭空拆成两块
    single = [
      { handle: 'a', x1: 0.0, y1: 0.0, x2: 1000.0, y2: 0.0 },
      { handle: 'b', x1: 0.0, y1: 2000.0, x2: 1000.0, y2: 2000.0 },
      { handle: 'c', x1: 0.0, y1: 0.0, x2: 0.0, y2: 2000.0 },
      { handle: 'd', x1: 1000.0, y1: 0.0, x2: 1000.0, y2: 2000.0 },
      { handle: 'e', x1: 950.0, y1: 0.0, x2: 950.0, y2: 2000.0 }
    ]
    single_report = Sulinecad::StructuralAnalyzer.analyze(single)
    single_sides = single_report['boards'].select { |b| b['kind'] == 'right_side' }
    assert(single_sides.length == 1, "无拼接缝时侧板应为 1 块，实际 #{single_sides.length}")
    assert(single_report['assemblies'].empty?, '无拼接缝时不应生成拼接组件')
    results << 'PASS no-false-joint'

    # 12) DXF LINE 解析
    dxf = <<~DXF
      0
      LINE
      5
      61
      8
      0
      10
      0.0
      20
      0.0
      11
      100.0
      21
      0.0
      0
      LINE
      5
      62
      8
      0
      10
      0.0
      20
      0.0
      11
      0.0
      21
      100.0
    DXF
    parsed = Sulinecad::StructuralAnalyzer.parse_dxf(dxf)
    assert(parsed.length == 2, "DXF 应解析出 2 条 LINE，实际 #{parsed.length}")
    assert(parsed.map { |s| s[:handle] } == %w[61 62], 'DXF Handle 解析错误')
    results << 'PASS dxf'

    # 13) 原始坐标偏移时默认平移到左下角原点，结论不变
    shifted = segments.map do |seg|
      seg.merge(x1: seg[:x1] + 10_000, y1: seg[:y1] + 5_000,
                x2: seg[:x2] + 10_000, y2: seg[:y2] + 5_000)
    end
    shifted_report = Sulinecad::StructuralAnalyzer.analyze(shifted)
    shifted_joint = shifted_report['assemblies'].first['joints'].first
    assert((shifted_joint['position'] - 2127.0).abs < 0.01,
           "平移后拼接位置错误：#{shifted_joint['position']}")
    assert(shifted_report['counts'] == counts, '平移后统计结果变化')
    raw = Sulinecad::StructuralAnalyzer.analyze(shifted, normalize_origin: false)
    raw_joint = raw['assemblies'].first['joints'].first
    assert((raw_joint['position'] - 7127.0).abs < 0.01,
           "关闭平移后应保留绝对坐标：#{raw_joint['position']}")
    results << 'PASS normalize-origin'

    # 14) 顶板沿 X 方向拼接：两块板 + 一条竖缝
    split_top = [
      { handle: '1', x1: 0.0, y1: 0.0, x2: 2000.0, y2: 0.0 },
      { handle: '2', x1: 0.0, y1: 1000.0, x2: 2000.0, y2: 1000.0 },
      { handle: '3', x1: 0.0, y1: 0.0, x2: 0.0, y2: 1000.0 },
      { handle: '4', x1: 2000.0, y1: 0.0, x2: 2000.0, y2: 1000.0 },
      { handle: '5', x1: 0.0, y1: 930.0, x2: 2000.0, y2: 930.0 },
      { handle: '6', x1: 1000.0, y1: 930.0, x2: 1000.0, y2: 1000.0 }
    ]
    top_report = Sulinecad::StructuralAnalyzer.analyze(split_top)
    assert(top_report['counts']['boards'] == 2, '分段顶板应识别为 2 块')
    assert(top_report['assemblies'].length == 1, '分段顶板应生成 1 个拼接组件')
    top_joint = top_report['assemblies'].first['joints'].first
    assert(top_joint['axis'] == 'x' && (top_joint['position'] - 1000.0).abs < 0.01,
           "顶板拼接位置错误：#{top_joint.inspect}")
    assert(top_joint['handles'] == ['6'], "顶板拼接 Handle 错误：#{top_joint['handles'].inspect}")
    assert(top_report['counts']['continuous_panels'].zero?, '顶板分段是真实拼接，不应合并为连续板')
    results << 'PASS split-top'

    # 15) 侧板分三段：一个组件两条缝
    split_side = [
      { handle: '1', x1: 0.0, y1: 0.0, x2: 1000.0, y2: 0.0 },
      { handle: '2', x1: 0.0, y1: 2000.0, x2: 1000.0, y2: 2000.0 },
      { handle: '3', x1: 0.0, y1: 0.0, x2: 0.0, y2: 2000.0 },
      { handle: '4', x1: 1000.0, y1: 0.0, x2: 1000.0, y2: 2000.0 },
      { handle: '5', x1: 950.0, y1: 0.0, x2: 950.0, y2: 2000.0 },
      { handle: '6', x1: 950.0, y1: 800.0, x2: 1000.0, y2: 800.0 },
      { handle: '7', x1: 950.0, y1: 1400.0, x2: 1000.0, y2: 1400.0 }
    ]
    side_report = Sulinecad::StructuralAnalyzer.analyze(split_side)
    assert(side_report['counts']['side_parts'] == 3, '三段侧板应识别为 3 块')
    side_assembly = side_report['assemblies'].first
    assert(side_assembly['role'] == 'right_side_panel', '三段侧板拼接角色错误')
    positions = side_assembly['joints'].map { |j| j['position'] }
    assert(positions == [800.0, 1400.0], "侧板拼接位置错误：#{positions.inspect}")
    results << 'PASS split-side'

    # 16) 图层直接标明门板：不再把门当「待确认」的正面区域
    door = [
      { handle: '1', layer: 'afu-门板', x1: 0.0, y1: 0.0, x2: 760.0, y2: 0.0 },
      { handle: '2', layer: 'afu-门板', x1: 760.0, y1: 0.0, x2: 760.0, y2: 397.0 },
      { handle: '3', layer: 'afu-门板', x1: 760.0, y1: 397.0, x2: 0.0, y2: 397.0 },
      { handle: '4', layer: 'afu-门板', x1: 0.0, y1: 397.0, x2: 0.0, y2: 0.0 }
    ]
    door_report = Sulinecad::StructuralAnalyzer.analyze(door, depth_mm: 600)
    assert(door_report['counts']['doors'] == 1, "门板图层应识别 1 扇门：#{door_report['counts'].inspect}")
    door_face = door_report['facades'].first
    assert(door_face['role'] == 'door', "门扇角色错误：#{door_face.inspect}")
    assert(door_face['certain'] == true, '图层确认的门扇不应再标歧义')
    assert(door_report['uncertainties'].none? { |u| u['kind'] == 'facade' },
           '门扇不应产生 facade 歧义')
    results << 'PASS door-layer'

    # 17) 没有图层时仍是待确认的正面区域
    plain = door.map { |seg| seg.merge(layer: nil) }
    plain_report = Sulinecad::StructuralAnalyzer.analyze(plain, depth_mm: 600)
    assert(plain_report['counts']['doors'].zero?, '无图层不应直接判为门')
    assert(plain_report['facades'].first['certain'] == false, '无图层正面区域应为待确认')
    assert(plain_report['uncertainties'].any? { |u| u['kind'] == 'facade' },
           '无图层正面区域应产生 facade 歧义')
    results << 'PASS facade-uncertain'

    # 18) 板件图层的窄板带 layer_role
    panel = [
      { handle: '1', layer: 'afu-板件', x1: 0.0, y1: 0.0, x2: 500.0, y2: 0.0 },
      { handle: '2', layer: 'afu-板件', x1: 500.0, y1: 0.0, x2: 500.0, y2: 18.0 },
      { handle: '3', layer: 'afu-板件', x1: 500.0, y1: 18.0, x2: 0.0, y2: 18.0 },
      { handle: '4', layer: 'afu-板件', x1: 0.0, y1: 18.0, x2: 0.0, y2: 0.0 }
    ]
    panel_report = Sulinecad::StructuralAnalyzer.analyze(panel, depth_mm: 600)
    assert(panel_report['counts']['boards'] == 1, '板件图层窄带应识别为 1 块板')
    assert(panel_report['boards'].first['layer_role'] == 'panel',
           "板件图层角色错误：#{panel_report['boards'].first.inspect}")
    results << 'PASS board-layer'

    # 19) 开门线是标注：不参与拓扑，门扇不会被切成三角形
    door_with_swing = door + [
      { handle: '5', layer: 'afu-开门线', x1: 380.0, y1: 0.0, x2: 0.0, y2: 397.0 },
      { handle: '6', layer: 'afu-开门线', x1: 380.0, y1: 0.0, x2: 760.0, y2: 397.0 }
    ]
    swing_report = Sulinecad::StructuralAnalyzer.analyze(door_with_swing, depth_mm: 600)
    assert(swing_report['input']['annotations'] == 2, '应识别 2 条开门线标注')
    assert(swing_report['normalized']['faces'] == 1,
           "开门线不应切分门扇：faces=#{swing_report['normalized']['faces']}")
    assert(swing_report['counts']['doors'] == 1, '门扇应仍是 1 扇')
    results << 'PASS swing-annotation'

    # 20) 同层横板被 18mm 竖隔板切段 → 一块连续板（panel_assembly 语义）
    split_shelf = [
      { handle: '1', x1: 0.0, y1: 0.0, x2: 1000.0, y2: 0.0 },
      { handle: '2', x1: 0.0, y1: 1000.0, x2: 1000.0, y2: 1000.0 },
      { handle: '3', x1: 0.0, y1: 0.0, x2: 0.0, y2: 1000.0 },
      { handle: '4', x1: 1000.0, y1: 0.0, x2: 1000.0, y2: 1000.0 },
      # 竖隔板 18mm：491 ~ 509
      { handle: '5', x1: 491.0, y1: 0.0, x2: 491.0, y2: 1000.0 },
      { handle: '6', x1: 509.0, y1: 0.0, x2: 509.0, y2: 1000.0 },
      # 层板被隔板切成左右两段
      { handle: '7', x1: 0.0, y1: 480.0, x2: 491.0, y2: 480.0 },
      { handle: '8', x1: 0.0, y1: 498.0, x2: 491.0, y2: 498.0 },
      { handle: '9', x1: 509.0, y1: 480.0, x2: 1000.0, y2: 480.0 },
      { handle: '10', x1: 509.0, y1: 498.0, x2: 1000.0, y2: 498.0 }
    ]
    split_shelf_report = Sulinecad::StructuralAnalyzer.analyze(split_shelf)
    shelves = split_shelf_report['boards'].select { |b| b['kind'] == 'shelf' }
    assert(shelves.length == 1, "被竖隔板切段的层板应合并为 1 块，实际 #{shelves.length}")
    assert((shelves.first['width'] - 1000.0).abs < 0.01,
           "连续层板宽度错误：#{shelves.first['width']}")
    assert(shelves.first['continuous'] == true, '连续层板应标记 continuous')
    assert(Array(shelves.first['pieces']).length == 2, '连续层板应保留 2 段证据')
    assert(split_shelf_report['counts']['continuous_panels'] == 1,
           "连续板计数错误：#{split_shelf_report['counts'].inspect}")
    assert(split_shelf_report['assemblies'].none? { |a| a['role'] == 'panel_assembly' },
           '连续层板不应再产生 panel_assembly')
    results << 'PASS continuous-shelf'

    # 21) 零厚度分割线切段也视为一块连续板
    zero_split = [
      { handle: '1', x1: 0.0, y1: 0.0, x2: 1000.0, y2: 0.0 },
      { handle: '2', x1: 0.0, y1: 1000.0, x2: 1000.0, y2: 1000.0 },
      { handle: '3', x1: 0.0, y1: 0.0, x2: 0.0, y2: 1000.0 },
      { handle: '4', x1: 1000.0, y1: 0.0, x2: 1000.0, y2: 1000.0 },
      { handle: '5', x1: 500.0, y1: 0.0, x2: 500.0, y2: 1000.0 },
      { handle: '6', x1: 0.0, y1: 480.0, x2: 1000.0, y2: 480.0 },
      { handle: '7', x1: 0.0, y1: 498.0, x2: 1000.0, y2: 498.0 }
    ]
    zero_report = Sulinecad::StructuralAnalyzer.analyze(zero_split)
    zero_shelves = zero_report['boards'].select { |b| b['kind'] == 'shelf' }
    assert(zero_shelves.length == 1, "零厚度分割线应合并为 1 块，实际 #{zero_shelves.length}")
    assert((zero_shelves.first['width'] - 1000.0).abs < 0.01, '零厚度分割线合并宽度错误')
    results << 'PASS continuous-zero-split'

    # 22) 关掉合并时回到旧行为（两块 + panel_assembly）
    legacy = Sulinecad::StructuralAnalyzer.analyze(zero_split, merge_continuous_panels: false)
    assert(legacy['boards'].count { |b| b['kind'] == 'shelf' } == 2, '关闭合并后应保留 2 段')
    assert(legacy['assemblies'].any? { |a| a['role'] == 'panel_assembly' },
           '关闭合并后应产生 panel_assembly')
    results << 'PASS merge-toggle'

    # 23) 侧板上宽下窄（50 → 150mm）：仍算同一块侧板的两段拼接
    wide_side = [
      { handle: '1', x1: 0.0, y1: 0.0, x2: 2050.0, y2: 0.0 },
      { handle: '2', x1: 0.0, y1: 2840.0, x2: 2050.0, y2: 2840.0 },
      { handle: '3', x1: 0.0, y1: 0.0, x2: 0.0, y2: 2840.0 },
      { handle: '4', x1: 2050.0, y1: 0.0, x2: 2050.0, y2: 2840.0 },
      { handle: '5', x1: 2000.0, y1: 0.0, x2: 2000.0, y2: 2127.0 },
      { handle: '6', x1: 1900.0, y1: 2127.0, x2: 1900.0, y2: 2840.0 },
      { handle: '7', x1: 1900.0, y1: 2127.0, x2: 2050.0, y2: 2127.0 }
    ]
    wide_report = Sulinecad::StructuralAnalyzer.analyze(wide_side, depth_mm: 402)
    wide_sides = wide_report['boards'].select { |b| b['kind'] == 'right_side' }
    assert(wide_sides.length == 2, "变宽度侧板应为 2 段，实际 #{wide_sides.length}")
    assert((wide_sides.map { |b| b['thickness'] }.sort - [50.0, 150.0]).all? { |v| v.abs < 0.01 },
           "侧板宽度错误：#{wide_sides.map { |b| b['thickness'] }.inspect}")
    wide_assembly = wide_report['assemblies'].first
    assert(wide_assembly && wide_assembly['role'] == 'right_side_panel', '变宽度侧板拼接角色错误')
    assert(wide_assembly['joints'].map { |j| j['position'] } == [2127.0],
           "变宽度侧板拼接位置错误：#{wide_assembly['joints'].map { |j| j['position'] }.inspect}")
    assert(wide_report['boards'].none? { |b| (b['x0'] - 0.0).abs < 0.01 && (b['x1'] - 2050.0).abs < 0.01 },
           '通宽大面被误判为侧板')

    # 窄高门板（图层已标明门板）不能被当成变宽度侧板
    narrow_door = wide_side.map do |seg|
      %w[6 7].include?(seg[:handle]) ? seg.merge(layer: 'afu-门板') : seg
    end
    narrow_report = Sulinecad::StructuralAnalyzer.analyze(narrow_door, depth_mm: 402)
    assert(narrow_report['boards'].count { |b| b['kind'] == 'right_side' } == 1,
           '门板图层的窄高面被误判为侧板')
    results << 'PASS wide-side'

    # 24) 来源身份证据：SketchUp 的 persistent_id 与 DXF Handle 分开保存
    with_ids = segments.each_with_index.map { |seg, i| seg.merge(entity_id: 1000 + i) }
    ids_report = Sulinecad::StructuralAnalyzer.analyze(with_ids, depth_mm: 600)
    assert(ids_report['input']['entity_ids'] == (1000..1018).to_a,
           "输入汇总应保留 19 个 entity_id：#{ids_report['input']['entity_ids'].inspect}")
    assert(ids_report['boards'].all? { |b| !Array(b['entity_ids']).empty? }, '板件缺少 entity_id 证据')
    assert(ids_report['facades'].all? { |f| !Array(f['entity_ids']).empty? }, '正面区域缺少 entity_id 证据')
    id_joint = ids_report['assemblies'].first['joints'].first
    assert(id_joint['entity_ids'] == [1014],
           "拼接缝 entity_id 错误：#{id_joint['entity_ids'].inspect}")
    assert(!Array(ids_report['assemblies'].first['entity_ids']).empty?,
           '拼接组件缺少 entity_id 汇总')
    assert(ids_report['boards'].all? { |b| Array(b['handles']).all? { |h| h.is_a?(String) } },
           'entity_id 不应混进 handles')
    assert(ids_report['counts'] == counts, '加入 entity_id 不应改变统计结果')
    results << 'PASS entity-evidence'

    # 25) 结构图：板件 / 拼接 / 区域连成可查询的关系图
    graph = report['graph']
    assert(graph, '报告缺少 graph')
    assert(graph['counts']['boards'] == 6, "结构图板件节点错误：#{graph['counts'].inspect}")
    assert(graph['counts']['joints'] == 1, '结构图拼接边错误')
    assert(graph['components'].length == 1, "结构图连通块错误：#{graph['components'].inspect}")
    assert(ids_report['graph']['counts']['boards'] == 6, '加入 entity_id 后结构图节点数变化')
    assert(Sulinecad::StructuralGraph.summary(graph).include?('结构图'), '结构图摘要缺失')
    results << 'PASS structural-graph'

    # 26) 容器面：外框套内框时，外层环面不计入正面区域，面积不重复累计
    nested = [
      { handle: 'n1', x1: 0.0, y1: 0.0, x2: 1000.0, y2: 0.0 },
      { handle: 'n2', x1: 1000.0, y1: 0.0, x2: 1000.0, y2: 2000.0 },
      { handle: 'n3', x1: 1000.0, y1: 2000.0, x2: 0.0, y2: 2000.0 },
      { handle: 'n4', x1: 0.0, y1: 2000.0, x2: 0.0, y2: 0.0 },
      { handle: 'n5', x1: 300.0, y1: 700.0, x2: 700.0, y2: 700.0 },
      { handle: 'n6', x1: 700.0, y1: 700.0, x2: 700.0, y2: 1300.0 },
      { handle: 'n7', x1: 700.0, y1: 1300.0, x2: 300.0, y2: 1300.0 },
      { handle: 'n8', x1: 300.0, y1: 1300.0, x2: 300.0, y2: 700.0 }
    ]
    nested_report = Sulinecad::StructuralAnalyzer.analyze(nested)
    assert(nested_report['counts']['containers'] == 1, "外框套内框应有 1 个容器面：#{nested_report['counts'].inspect}")
    assert(nested_report['counts']['facades'] == 1, "容器面不应计入正面区域：#{nested_report['counts'].inspect}")
    assert(nested_report['containers'].first['face'] == 0, '容器面应是最外层闭合面')
    assert(Sulinecad::StructuralAnalyzer.summary(nested_report).include?('容器面'), '摘要应显示容器面')
    legacy = Sulinecad::StructuralAnalyzer.analyze(nested, detect_containers: false)
    assert(legacy['counts']['facades'] == 2, "detect_containers:false 应回到 2 个正面区域：#{legacy['counts'].inspect}")
    assert(legacy['counts']['containers'].zero?, 'detect_containers:false 不应有容器面')
    results << 'PASS container-face'

    results.join(' | ')
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_structural_analyzer_test_result = StructuralAnalyzerTest.run
