# frozen_string_literal: true

# 在 SketchUp Ruby 控制台执行：
#   load '<项目目录>/test/test_settings_cache_dir.rb'
#   SulinecadSettingsCacheDirTest.run

module SulinecadSettingsCacheDirTest
  ROOT = (File.expand_path('..', __dir__) + '/').freeze

  def self.run
    %w[lib/settings.rb lib/debug_log.rb lib/clipboard_reader.rb
       lib/correction_report.rb].each { |file| load ROOT + file }

    require 'tmpdir'
    require 'fileutils'

    settings = Sulinecad::Settings
    original = settings.load

    begin
      settings.save(original.merge('cache_dir' => ''))
      raise '留空应使用系统临时目录' unless settings.cache_dir == Dir.tmpdir

      target = File.join(Dir.tmpdir, 'sulinecad_cache_dir_test')
      FileUtils.rm_rf(target)

      settings.save(original.merge('cache_dir' => target))
      raise '缓存目录未生效' unless settings.cache_dir == target
      raise '目录未自动创建' unless File.directory?(target)

      raise '日志路径错误' unless Sulinecad::DebugLog.path == File.join(target, 'sulinecad_debug.log')
      raise 'DWG 缓存路径错误' unless Sulinecad::ClipboardReader.work_dir == File.join(target, 'sulinecad_paste')

      report = Sulinecad::CorrectionReport.send(:write_file, '{}')
      raise '纠正报告路径错误' unless report.start_with?(target)
    ensure
      settings.save(original)
      FileUtils.rm_rf(target)
    end

    'PASS settings_cache_dir (default + custom + three consumers)'
  end
end
