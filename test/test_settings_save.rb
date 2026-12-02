# frozen_string_literal: true

# 在 SketchUp Ruby 控制台执行：
#   load '<项目目录>/test/test_settings_save.rb'
#   SulinecadSettingsSaveTest.run

module SulinecadSettingsSaveTest
  ROOT = (File.expand_path('..', __dir__) + '/').freeze

  def self.run
    load ROOT + 'lib/settings.rb'
    settings = Sulinecad::Settings
    original = settings.load

    begin
      # 设置面板只提交它展示的字段；未提交的字段必须保留原值，不能变成 nil。
      settings.save(original.merge('depth_mm' => 401))
      partial = { 'depth_mm' => 402 }
      settings.save(partial)
      saved = settings.load

      raise 'depth_mm 未保存' unless saved['depth_mm'] == 402
      raise 'tolerance_mm 被写成 nil' if saved['tolerance_mm'].nil?
      raise 'back_side 被写成 nil' if saved['back_side'].nil?
      raise 'cache_dir 被写成 nil' if saved['cache_dir'].nil?
      raise '未提交字段被重置' unless saved['tolerance_mm'] == original['tolerance_mm']

      # 旧设置文件里残留的 null 应回退默认值，不能让容差变成 0。
      corrupted = original.merge('tolerance_mm' => nil, 'back_side' => nil)
      File.write(settings.path, JSON.pretty_generate(corrupted), encoding: 'UTF-8')
      recovered = settings.load
      raise 'null tolerance_mm 未回退默认值' unless recovered['tolerance_mm'] == 0.025
      raise 'null back_side 未回退默认值' unless recovered['back_side'] == 'min_y'
    ensure
      settings.save(original)
    end

    'PASS settings_save (partial payload keeps defaults)'
  end
end
