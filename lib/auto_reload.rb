# frozen_string_literal: true

require_relative 'settings'

module Sulinecad
  # 自动热重载：每 2 秒检查源码文件的 mtime/大小，稳定 1.5 秒后自动调用 Sulinecad.reload。
  # 只在空闲（选择工具）时重载，避免打断正在进行的放置/绘制操作。
  # 状态放在全局变量里：重载会重新定义本模块，实例变量会丢失，全局变量不会。
  module AutoReload
    INTERVAL = 2.0
    QUIET_SECONDS = 1.5

    SOURCE_FILES = %w[
      lib/settings.rb lib/debug_log.rb lib/cabinet_type.rb lib/board_semantics.rb lib/loop_finder.rb
      lib/board_relations.rb lib/feature_extractor.rb lib/threshold_learner.rb lib/generation_trace.rb
      lib/trace_inspector_tool.rb lib/trial_compare.rb lib/trial_compare_tool.rb
      lib/l2_trainer.rb
      lib/case_template.rb lib/cabinet_builder.rb lib/clipboard_reader.rb
      lib/placement_tool.rb lib/cad_paste.rb lib/inspector.rb lib/case_library.rb
      lib/correction_report.rb
      ui/settings_dialog.rb ui/board_relations_dialog.rb ui/correction_report_dialog.rb
    ].freeze

    class << self
      def state
        $sulinecad_auto_reload_state ||= { signatures: nil, pending_at: nil, timer_id: nil }
      end

      def start
        store = state
        return store[:timer_id] if store[:timer_id]

        store[:signatures] = snapshot
        store[:pending_at] = nil
        store[:timer_id] = UI.start_timer(INTERVAL, true) { check }
        DebugLog.log('AutoReload: started')
        store[:timer_id]
      end

      def stop
        store = state
        if store[:timer_id]
          UI.stop_timer(store[:timer_id])
          store[:timer_id] = nil
          DebugLog.log('AutoReload: stopped')
        end
        true
      end

      def enabled?
        Sulinecad::Settings.load['auto_reload'] != false
      rescue StandardError
        true
      end

      def watched_files
        root = File.expand_path('..', __dir__)
        SOURCE_FILES.map { |file| File.join(root, file) } +
          [File.join(root, 'sulinecad.rb'), Sulinecad::Settings.path]
      end

      def snapshot
        watched_files.each_with_object({}) do |path, hash|
          hash[path] = File.file?(path) ? [File.mtime(path).to_f, File.size(path)] : nil
        end
      end

      def safe_to_reload?
        model = Sketchup.active_model
        return false if model.nil?

        tool = model.tools.active_tool_name.to_s
        tool.empty? || tool == 'SelectionTool'
      rescue StandardError
        false
      end

      def check
        store = state
        current = snapshot
        if current == store[:signatures]
          store[:pending_at] = nil
          return
        end
        return unless enabled?

        now = Time.now.to_f
        store[:pending_at] ||= now
        return if now - store[:pending_at] < QUIET_SECONDS
        return unless safe_to_reload?

        store[:signatures] = current
        store[:pending_at] = nil
        result = Sulinecad.reload
        DebugLog.log("AutoReload: reloaded -> #{result}")
      rescue StandardError => e
        DebugLog.log("AutoReload check failed: #{e.message}")
      end
    end
  end
end
