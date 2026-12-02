# frozen_string_literal: true

module Sulinecad
  # 导出纠正报告前的确认窗口：显示自动识别的三个对象，允许交换生成/纠正方向。
  class CorrectionReportDialog
    class << self
      def show(info, &callback)
        @callback = callback
        @dialog = UI::HtmlDialog.new(
          dialog_title: 'Sulinecad 纠正报告确认',
          width: 560, height: 330, center: true, resizable: false
        )
        @dialog.set_html(html(info))
        @dialog.add_action_callback('choose') do |_context, value|
          finish(value == 'swap' ? :swap : :confirm)
        end
        @dialog.add_action_callback('cancel') { |_context| finish(nil) }
        @dialog.show
      end

      private

      def finish(choice)
        dialog = @dialog
        @dialog = nil
        callback = @callback
        @callback = nil
        dialog.close rescue nil
        callback.call(choice) if callback
      end

      def html(info)
        <<~HTML
          <!DOCTYPE html>
          <html><head><meta charset="utf-8">
          <style>
            body { font-family: "Microsoft YaHei", sans-serif; font-size: 13px;
                   margin: 0; padding: 16px; color: #222; }
            h3 { margin: 0 0 12px; font-size: 16px; }
            table { width: 100%; border-collapse: collapse; margin-bottom: 12px; }
            th, td { border: 1px solid #ddd; padding: 7px 9px; text-align: left; }
            th { width: 96px; background: #f5f5f5; }
            .hint { background: #fff8e1; padding: 9px; border-left: 4px solid #f0ad4e;
                    margin-bottom: 14px; line-height: 1.6; }
            .buttons { text-align: right; }
            button { padding: 7px 16px; margin-left: 6px; cursor: pointer; font-size: 13px; }
            .primary { background: #4a90d9; color: white; border: 1px solid #3a78b5; }
          </style></head>
          <body>
            <h3>确认纠正报告的三个对象</h3>
            <div class="hint">
              插件按「定义名含 dwg」或「CAD 来源标记」识别源线框，并用当前代码
              <b>重新生成</b>一份柜体来判断方向：更接近重新生成结果的是生成柜体。<br>
              #{direction_hint(info[:direction])}
            </div>
            <table>
              <tr><th>源线框</th><td>#{escape(info[:source])}</td></tr>
              <tr><th>生成柜体</th><td>#{escape(info[:generated])}　(ID #{info[:generated_id]}, #{info[:generated_boards]} 块板, 其中门板 #{info[:generated_doors]})</td></tr>
              <tr><th>纠正柜体</th><td>#{escape(info[:corrected])}　(ID #{info[:corrected_id]}, #{info[:corrected_boards]} 块板, 其中门板 #{info[:corrected_doors]})</td></tr>
            </table>
            <div class="buttons">
              <button onclick="sketchup.cancel()">取消</button>
              <button onclick="sketchup.choose('swap')">交换生成/纠正</button>
              <button class="primary" onclick="sketchup.choose('confirm')">确定导出</button>
            </div>
          </body></html>
        HTML
      end

      def direction_hint(direction)
        return '未做方向推断，沿用 entityID 升序。' if direction.nil?

        status = value(direction, :status).to_s
        confidence = value(direction, :confidence)
        evidence = value(direction, :evidence).to_s
        warning = value(direction, :warning)
        label = case status
                when 'ok' then '方向已自动确认'
                when 'swapped' then '方向已自动交换'
                when 'ambiguous' then '方向不确定'
                when 'swapped_by_user' then '已按用户选择交换'
                else '方向未确认'
                end
        parts = ["<b>#{escape(label)}</b>"]
        parts << "置信度 #{format('%.2f', confidence)}" unless confidence.nil?
        parts << escape(evidence) unless evidence.empty?
        parts << "<span style=\"color:#c0392b\">#{escape(warning)}</span>" if warning
        parts.join('　')
      end

      def value(hash, key)
        return nil unless hash.respond_to?(:[])

        result = hash[key]
        return result unless result.nil?

        result = hash[key.to_s]
        return result unless result.nil?

        hash[key.to_sym]
      end

      def escape(value)
        value.to_s.gsub('&', '&amp;').gsub('<', '&lt;').gsub('>', '&gt;')
      end
    end
  end
end
