# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_correction_analyzer.rb'; $su_correction_analyzer_test_result
#
# 验证纠正报告的差异分类：柜深参数 / 改名换材质 / 结构性增删。
# 纯数据，不依赖模型。

module SulinecadCorrectionAnalyzerTest
  ROOT = (File.expand_path('..', __dir__) + '/').freeze

  def self.run
    load ROOT + 'lib/correction_analyzer.rb'

    depth_diff = [
      { type: 'changed', name: '左侧板', changes: [
        { field: 'y1', from: 402.0, to: 550.0 }
      ] },
      { type: 'changed', name: '背板', changes: [
        { field: 'y0', from: 384.0, to: 532.0 },
        { field: 'y1', from: 402.0, to: 550.0 }
      ] }
    ]
    depth = Sulinecad::CorrectionAnalyzer.classify(depth_diff)
    raise "柜深未识别：#{depth[:counts].inspect}" unless (depth[:depth_delta].to_f - 148.0).abs < 0.01
    raise "柜深被当成结构：#{depth[:structural].inspect}" unless depth[:structural].empty?
    raise "柜深条数错误：#{depth[:parameter].length}" unless depth[:parameter].length == 2

    cosmetic_diff = [
      { type: 'changed', name: '格子薄板', changes: [
        { field: 'name', from: '', to: '见光板' },
        { field: 'material', from: '浅灰', to: 'default' }
      ] }
    ]
    cosmetic = Sulinecad::CorrectionAnalyzer.classify(cosmetic_diff)
    raise "外观差异被当成结构：#{cosmetic[:structural].inspect}" unless cosmetic[:structural].empty?
    raise '外观差异条数错误' unless cosmetic[:cosmetic].length == 1

    structural_diff = [
      { type: 'missing', name: '见光板',
        board: { 'name' => '见光板', 'x0' => 1449.0, 'z0' => 18.0,
                 'x1' => 1467.0, 'z1' => 2100.0 } },
      { type: 'extra', name: '格子薄板',
        board: { 'name' => '格子薄板', 'x0' => 1467.0, 'z0' => 1500.0,
                 'x1' => 1950.0, 'z1' => 2100.0 } },
      { type: 'changed', name: '底板', changes: [
        { field: 'x0', from: 18.0, to: 0.0 }
      ] }
    ]
    structural = Sulinecad::CorrectionAnalyzer.classify(structural_diff)
    unless structural[:counts][:structural] == 3
      raise "结构差异条数错误：#{structural[:counts].inspect}"
    end

    patterns = structural[:patterns]
    raise "规则候选模式错误：#{patterns.inspect}" unless patterns.keys.any? { |p| p.start_with?('+见光板') }
    raise '未识别删除候选' unless patterns.keys.any? { |p| p.start_with?('-格子薄板') }
    raise '未识别变更候选' unless patterns.keys.any? { |p| p.start_with?('~底板') }

    summary = Sulinecad::CorrectionAnalyzer.summarize(structural)
    raise "摘要错误：#{summary}" unless summary.include?('结构 3')

    'PASS correction_analyzer (depth / cosmetic / structural)'
  end
end

$su_correction_analyzer_test_result = SulinecadCorrectionAnalyzerTest.run
