# frozen_string_literal: true

# 在 SketchUp Ruby 控制台执行：
#   load '<项目目录>/test/test_settings_dialog.rb'
#   SulinecadSettingsDialogTest.run

module SulinecadSettingsDialogTest
  ROOT = (File.expand_path('..', __dir__) + '/').freeze

  def self.run
    %w[lib/settings.rb ui/settings_dialog.rb].each { |file| load ROOT + file }

    html = Sulinecad::SettingsDialog.html(Sulinecad::Settings.load)

    # 通过 window.location.href 传 JSON 会被当成非法 URL，页面跳到 chrome-error，
    # Ruby 回调根本不会触发。必须直接用 sketchup.save_settings(字符串)。
    unless html.include?('sketchup.save_settings(JSON.stringify(payload))')
      raise '保存按钮未使用 sketchup 直接调用（JSON 字符串）'
    end
    if html.match?(/window\.location\.href\s*=/)
      raise '保存按钮仍在用 window.location.href 传回调'
    end

    raise '缺少缓存目录输入框' unless html.include?('id="cache_dir"')
    raise '缺少目录浏览回调' unless html.include?('sketchup.browse_cache_dir()')
    raise '缺少闭合矩形门开关' unless html.include?('id="door_from_duplicate_lines"')
    raise '闭合矩形门开关未提交' unless html.include?('door_from_duplicate_lines: q(')
    raise '缺少结构图拆板开关' unless html.include?('id="use_structural_graph"')
    raise '结构图拆板开关未提交' unless html.include?('use_structural_graph: q(')
    raise '结构图拆板开关默认应关闭' unless Sulinecad::Settings::DEFAULTS['use_structural_graph'] == false

    'PASS settings_dialog (JS transport + cache dir UI + door switch + graph switch)'
  end
end
