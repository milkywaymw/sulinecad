# frozen_string_literal: true

# 在 SketchUp Ruby 控制台执行：
#   load '<项目目录>/test/test_correction_report.rb'
#   SulinecadCorrectionReportTest.run

module SulinecadCorrectionReportTest
  ROOT = (File.expand_path('..', __dir__) + '/').freeze

  def self.run
    %w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb
       lib/board_relations.rb lib/case_library.rb lib/correction_report.rb].each do |file|
      load ROOT + file
    end

    left = { 'name' => '左侧板', 'board_id' => 1, 'material' => '',
             'x0' => 0, 'x1' => 18, 'y0' => 0, 'y1' => 350, 'z0' => 0, 'z1' => 2400 }
    thin = { 'name' => '格子薄板', 'board_id' => 2, 'material' => '浅灰',
             'x0' => 18, 'x1' => 200, 'y0' => 0, 'y1' => 18, 'z0' => 0, 'z1' => 1000 }
    back = { 'name' => '背板', 'board_id' => 3, 'material' => '',
             'x0' => 18, 'x1' => 1302, 'y0' => 332, 'y1' => 350, 'z0' => 0, 'z1' => 2400 }
    shelf = { 'name' => '中间横板', 'board_id' => 4, 'material' => '',
              'x0' => 18, 'x1' => 1302, 'y0' => 0, 'y1' => 350, 'z0' => 800, 'z1' => 818 }

    generated = [left, thin, back]
    corrected = [left,
                 thin.merge('z1' => 1200, 'material' => 'default'),
                 back,
                 shelf]

    diff = Sulinecad::CorrectionReport.diff_boards(generated, corrected)
    types = diff.map { |entry| entry[:type] }.sort
    raise "差异类型错误：#{types.inspect}" unless types == %w[changed missing]

    changed = diff.find { |entry| entry[:type] == 'changed' }
    fields = changed[:changes].map { |change| change[:field] }.sort
    raise "变更字段错误：#{fields.inspect}" unless fields == %w[material z1]

    missing = diff.find { |entry| entry[:type] == 'missing' }
    raise '缺失板件名称错误' unless missing[:name] == '中间横板'

    reverse = Sulinecad::CorrectionReport.diff_boards(corrected, generated)
    reverse_extra = reverse.select { |entry| entry[:type] == 'extra' }
    raise '反向对比应识别出多出的板件' unless reverse_extra.any? { |entry| entry[:name] == '中间横板' }

    'PASS correction_report (diff: changed + missing, reverse: extra)'
  end
end
