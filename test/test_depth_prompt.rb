# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_depth_prompt.rb'; $su_depth_prompt_test_result
#
# 验证「落位后弹窗输入深度」的默认值逻辑：
#   - last_depth_mm 会持久化，下次作为默认值。
#   - 保存 last_depth_mm 不修改 depth_mm 设置。
#   - 没有 last_depth_mm 时回退 depth_mm。
#
# 会临时改写设置文件，测试结束恢复原内容。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb].each { |file| load root + file }

module SulinecadDepthPromptTest
  module_function

  def run
    path = Sulinecad::Settings.path
    backup = File.exist?(path) ? File.read(path, encoding: 'UTF-8') : nil
    begin
      assert(Sulinecad::Settings::DEFAULTS.key?('last_depth_mm'),
             '缺少 last_depth_mm 默认项')
      original_depth = Sulinecad::Settings.load['depth_mm'].to_f

      Sulinecad::Settings.save('last_depth_mm' => 555.0)
      assert(Sulinecad::Settings.load['last_depth_mm'].to_f == 555.0,
             '上次深度未持久化')
      assert((Sulinecad::Settings.load['depth_mm'].to_f - original_depth).abs < 0.01,
             '保存上次深度不应改 depth_mm')
      assert(Sulinecad.default_depth == 555.0,
             "默认深度错误：#{Sulinecad.default_depth}")

      Sulinecad::Settings.save('last_depth_mm' => nil)
      assert(Sulinecad.default_depth == original_depth,
             "清空上次深度后应回退 depth_mm：#{Sulinecad.default_depth}")

      'PASS last-depth-persisted | PASS depth-untouched | PASS fallback-default'
    ensure
      if backup
        File.write(path, backup, encoding: 'UTF-8')
      elsif File.exist?(path)
        File.delete(path)
      end
    end
  end

  def assert(condition, message)
    raise message unless condition
  end
end

$su_depth_prompt_test_result = SulinecadDepthPromptTest.run
