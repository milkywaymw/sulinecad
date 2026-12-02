# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_case_report.rb'; $su_case_report_test_result
#
# 纯数据测试（不需要 SketchUp 模型）：纠正报告 -> 案例 -> 按签名回放，
# 以及柜深变化时用模板 / 参数关系重算，而不是丢弃案例。

require 'tmpdir'

root = File.expand_path('..', __dir__) + '/'
%w[lib/debug_log.rb lib/case_library.rb].each { |file| load root + file }

module CaseReportTest
  MM = 25.4
  X = [0.0, 50.0, 800.0, 1550.0, 1600.0].freeze
  Z = [0.0, 600.0, 2100.0, 2750.0, 2800.0].freeze

  # 两块板/列的两列衣柜：框架 5 块 + 每列 2 块。
  def self.boards
    list = [
      ['前饰条', 'default', 0.0, 0.0, 0.0, 50.0, 18.0, 2800.0],
      ['右侧板', 'default', 1550.0, 0.0, 0.0, 1600.0, 402.0, 2800.0],
      ['底板', 'default', 50.0, 18.0, 0.0, 1550.0, 384.0, 18.0],
      ['横向板', 'default', 50.0, 18.0, 2750.0, 1550.0, 402.0, 2768.0],
      ['背板', 'default', 50.0, 384.0, 0.0, 1550.0, 402.0, 2750.0]
    ]
    [50.0, 800.0].each do |left|
      right = left + 750.0
      list << ['格子薄板', '浅灰', left, 0.0, 2100.0, right, 18.0, 2750.0]
      list << ['', '', left, 0.0, 600.0, right, 18.0, 2100.0]
    end
    list.map do |name, material, x0, y0, z0, x1, y1, z1|
      { 'name' => name, 'material' => material, 'board_id' => nil,
        'kind' => material == '浅灰' ? '门板' : '结构板',
        'x0' => x0, 'y0' => y0, 'z0' => z0, 'x1' => x1, 'y1' => y1, 'z1' => z1 }
    end
  end

  def self.segments
    inch = ->(value) { value / MM }
    pairs = []
    # 外框
    pairs << [[0.0, 0.0], [1600.0, 0.0]]
    pairs << [[1600.0, 0.0], [1600.0, 2800.0]]
    pairs << [[1600.0, 2800.0], [0.0, 2800.0]]
    pairs << [[0.0, 2800.0], [0.0, 0.0]]
    # 侧板 + 中列竖线
    [50.0, 800.0, 1550.0].each do |x|
      pairs << [[x, 0.0], [x, 2800.0]]
    end
    # 通宽横线
    [600.0, 2100.0, 2750.0].each do |z|
      pairs << [[50.0, z], [1550.0, z]]
    end
    pairs.map { |a, b| [[inch.call(a[0]), inch.call(a[1])], [inch.call(b[0]), inch.call(b[1])]] }
  end

  def self.report(boards, direction: { 'status' => 'ok', 'stale' => false })
    {
      'exported_at' => '2026-12-02T00:00:00+08:00',
      'version' => '1.38.0',
      'source' => { 'name' => '衣柜_2026-12-02-00-00-00',
                    'signature' => Sulinecad::CaseLibrary.signature_from_segments(segments) },
      'settings' => { 'board_thickness_mm' => 18.0, 'depth_mm' => 402.0 },
      'cabinets' => { 'corrected' => { 'boards' => boards } },
      'analysis' => { 'direction' => direction }
    }
  end

  def self.settings(depth)
    { 'board_thickness_mm' => 18.0, 'depth_mm' => depth,
      'thin_panel_material' => '浅灰', 'body_material' => 'default' }
  end

  def self.run
    temp = File.join(Dir.tmpdir, 'sulinecad_cases_report_test.json')
    File.delete(temp) if File.exist?(temp)
    old_path = Sulinecad::CaseLibrary.path
    Sulinecad::CaseLibrary.path = temp
    results = []

    begin
      data = report(boards)
      status = Sulinecad::CaseLibrary.report_import_status(data)
      assert(status[:trusted], 'v1.38.0 报告方向应为可信')
      assert(status[:boards] == 9, "报告板数错误：#{status[:boards]}")
      assert(status[:width_delta].to_f.abs < 0.1, "宽度不一致：#{status[:width_delta]}")
      results << 'PASS status'

      # 1) 预览不写盘
      preview = Sulinecad::CaseLibrary.save_from_report(data, persist: false)
      assert(Sulinecad::CaseLibrary.load['cases'].empty?, '预览模式不应写盘')
      assert(preview && preview['boards'].length == 9, '预览板件数错误')
      results << 'PASS preview'

      # 2) 导入案例 + 模板回放一致
      record = Sulinecad::CaseLibrary.save_from_report(data, persist: true)
      assert(Sulinecad::CaseLibrary.load['cases'].length == 1, '导入后案例数错误')
      assert(record['template'].is_a?(Hash), '未生成列模板')
      diff = Sulinecad::CaseLibrary.template_replay_diff(record)
      assert(diff && diff['ok'], "模板回放不一致：#{diff.inspect[0, 200]}")
      assert(record['source_name'] == '衣柜_2026-12-02-00-00-00', '源线框名未保留')
      assert(record['cabinet_type'] == '衣柜', "柜类型错误：#{record['cabinet_type']}")
      results << 'PASS import/replay'

      # 3) 同签名直接命中
      hit = Sulinecad::CaseLibrary.find(segments, settings(402.0))
      assert(hit && hit['matched_by'].nil?, '同签名未精确命中')
      results << 'PASS exact-hit'

      # 4) 柜深变化：仍命中，并按当前深度重算
      deep = Sulinecad::CaseLibrary.find(segments, settings(550.0))
      assert(deep, '改深后未命中案例')
      assert(deep['matched_by'] == 'depth', "改深后未走深度回放：#{deep && deep['matched_by']}")
      breakpoints = Sulinecad::CaseLibrary.breakpoints_from_signature(record['signature'])
      replayed = Sulinecad::CaseTemplate.boards(deep['template'], breakpoints, settings(550.0))
      back = replayed.find { |board| board['name'] == '背板' }
      assert(back && (back['y1'] - 550.0).abs < 0.1, "改深后背板未跟随：#{back && back['y1']}")
      assert((back['y0'] - 532.0).abs < 0.1, "改深后背板前移错误：#{back && back['y0']}")
      results << 'PASS depth-replay'

      # 5) 贴到外沿的板不能被当成列板（否则回放会少一个边框宽度）
      uneven = boards.map(&:dup)
      uneven << { 'name' => '格子薄板', 'material' => '浅灰', 'board_id' => nil,
                  'x0' => 800.0, 'y0' => 0.0, 'z0' => 600.0,
                  'x1' => 1600.0, 'y1' => 18.0, 'z1' => 2100.0 }
      edge = Sulinecad::CaseLibrary.save_from_report(report(uneven), persist: false)
      assert(edge['template'].nil?, '跨到外沿的板不应生成列模板')
      results << 'PASS border-guard'

      # 6) 没有方向判定的老报告默认不可信
      old = report(boards)
      old.delete('analysis')
      assert(!Sulinecad::CaseLibrary.report_import_status(old)[:trusted], '老报告不应默认可信')
      results << 'PASS untrusted'

      results.join(' | ')
    ensure
      Sulinecad::CaseLibrary.path = old_path
      File.delete(temp) if File.exist?(temp)
    end
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_case_report_test_result = CaseReportTest.run
