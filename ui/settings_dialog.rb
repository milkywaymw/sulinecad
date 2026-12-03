# frozen_string_literal: true

require 'json'
require 'tmpdir'

module Sulinecad
  module SettingsDialog
    def self.show
      settings = Settings.load
      dialog = UI::HtmlDialog.new(
        dialog_title: 'Sulinecad 设置',
        preferences_key: 'SulinecadSettings',
        width: 380,
        height: 640,
        resizable: false
      )
      dialog.set_html(html(settings))
      dialog.add_action_callback('save_settings') do |_context, payload|
        begin
          stored = JSON.parse(payload)
          stored['cache_dir'] = stored['cache_dir'].to_s.strip
          Settings.save(stored)
          dialog.close
          UI.messagebox('设置已保存。')
        rescue StandardError => e
          UI.messagebox("保存失败：#{e.message}")
        end
      end
      dialog.add_action_callback('browse_cache_dir') do |_context|
        begin
          current = Settings.load['cache_dir'].to_s
          options = { title: '选择缓存目录' }
          options[:directory] = current unless current.empty?
          chosen = UI.select_directory(options)
          if chosen && !chosen.to_s.empty?
            dialog.execute_script(
              "document.getElementById('cache_dir').value = #{chosen.to_s.to_json};"
            )
          end
        rescue StandardError => e
          UI.messagebox("选择目录失败：#{e.message}")
        end
      end
      dialog.add_action_callback('cancel') { |_context| dialog.close }
      dialog.show
    end

    def self.html(settings)
      value = ->(key) { settings[key].to_s }
      <<~HTML
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
          <meta charset="utf-8">
          <style>
            body { font-family: "Microsoft YaHei", sans-serif; font-size: 13px; padding: 16px; color: #333; }
            h3 { margin: 0 0 12px; font-size: 16px; }
            label { display: block; margin: 10px 0 4px; }
            input[type=number], input[type=text] { width: 100%; box-sizing: border-box; padding: 5px 6px; }
            .row { display: flex; align-items: center; gap: 6px; margin-top: 10px; }
            .row label { margin: 0; }
            .row input[type=text] { flex: 1; width: auto; }
            .row button { padding: 5px 10px; white-space: nowrap; }
            .buttons { margin-top: 20px; display: flex; justify-content: flex-end; gap: 8px; }
            button { padding: 6px 16px; cursor: pointer; }
            .hint { color: #888; font-size: 11px; margin-top: 4px; }
          </style>
        </head>
        <body>
          <h3>Sulinecad 设置</h3>
          <div class="hint">柜体高度自动识别线框（本例 2400mm），离地高度固定 317.5mm。</div>
          <label>柜体深度（mm）</label>
          <input id="depth_mm" type="number" min="1" value="#{value.call('depth_mm')}">
          <label>板厚（mm）</label>
          <input id="board_thickness_mm" type="number" min="1" value="#{value.call('board_thickness_mm')}">
          <label>柜体命名前缀</label>
          <input id="name_prefix" type="text" value="#{value.call('name_prefix')}">
          <label>格子薄板材质（留空则不上色）</label>
          <input id="thin_panel_material" type="text" value="#{value.call('thin_panel_material')}">
          <label>柜体主体材质（实例层级，留空则不上色）</label>
          <input id="body_material" type="text" value="#{value.call('body_material')}">
          <label>门板材质（材质等于此名称即判定为柜门，留空则关闭）</label>
          <input id="door_material" type="text" value="#{value.call('door_material')}">
          <label>缓存目录（留空 = 系统临时目录）</label>
          <div class="row">
            <input id="cache_dir" type="text" placeholder="#{Dir.tmpdir}" value="#{value.call('cache_dir')}">
            <button type="button" onclick="sketchup.browse_cache_dir()">浏览...</button>
          </div>
          <div class="hint">粘贴的 DWG、纠正报告 JSON、调试日志都写在这里；支持 ~ 和环境变量。</div>
          <div class="row"><input id="keep_source_lines" type="checkbox" #{settings['keep_source_lines'] ? 'checked' : ''}><label for="keep_source_lines">保留原始 CAD 线框</label></div>
          <div class="row"><input id="ignore_inner_loops" type="checkbox" #{settings['ignore_inner_loops'] ? 'checked' : ''}><label for="ignore_inner_loops">过滤细长板厚线（推荐）</label></div>
          <div class="row"><input id="use_cases" type="checkbox" #{settings['use_cases'] ? 'checked' : ''}><label for="use_cases">优先使用案例库（命中时跳过规则推断）</label></div>
          <div class="row"><input id="door_from_duplicate_lines" type="checkbox" #{settings['door_from_duplicate_lines'] ? 'checked' : ''}><label for="door_from_duplicate_lines">重复画的闭合矩形视为门（关闭则只按开间推断）</label></div>
          <div class="row"><input id="merge_continuous_shelves" type="checkbox" #{settings['merge_continuous_shelves'] ? 'checked' : ''}><label for="merge_continuous_shelves">竖隔板切段的同层横板合并为一块连续板</label></div>
          <div class="row"><input id="use_structural_graph" type="checkbox" #{settings['use_structural_graph'] ? 'checked' : ''}><label for="use_structural_graph">按结构图拼接结论拆板（实验，M3-1）</label></div>
          <div class="row"><input id="auto_reload" type="checkbox" #{settings['auto_reload'] ? 'checked' : ''}><label for="auto_reload">源码变化时自动热重载（开发用）</label></div>
          <label>最小单元格边长（mm）</label>
          <input id="min_dimension_mm" type="number" min="0" value="#{value.call('min_dimension_mm')}">
          <label>最小单元格面积（m²）</label>
          <input id="min_area_m2" type="number" min="0" step="0.01" value="#{value.call('min_area_m2')}">
          <div class="hint">设置保存在插件目录 sulinecad_settings.json</div>
          <div class="buttons">
            <button onclick="sketchup.cancel()">取消</button>
            <button onclick="save()">保存</button>
          </div>
          <script>
            function save() {
              var q = function (id) { return document.getElementById(id); };
              var payload = {
                depth_mm: parseFloat(q('depth_mm').value),
                board_thickness_mm: parseFloat(q('board_thickness_mm').value),
                name_prefix: q('name_prefix').value,
                thin_panel_material: q('thin_panel_material').value.trim(),
                body_material: q('body_material').value.trim(),
                door_material: q('door_material').value.trim(),
                cache_dir: q('cache_dir').value.trim(),
                keep_source_lines: q('keep_source_lines').checked,
                ignore_inner_loops: q('ignore_inner_loops').checked,
                use_cases: q('use_cases').checked,
                door_from_duplicate_lines: q('door_from_duplicate_lines').checked,
                merge_continuous_shelves: q('merge_continuous_shelves').checked,
                use_structural_graph: q('use_structural_graph').checked,
                auto_reload: q('auto_reload').checked,
                min_dimension_mm: parseFloat(q('min_dimension_mm').value),
                min_area_m2: parseFloat(q('min_area_m2').value)
              };
              // 必须直接调用 sketchup 回调并传 JSON 字符串：
              // 用 window.location.href 拼回调会被当成非法 URL，页面跳到 chrome-error，Ruby 收不到参数。
              sketchup.save_settings(JSON.stringify(payload));
            }
          </script>
        </body>
        </html>
      HTML
    end
  end
end
