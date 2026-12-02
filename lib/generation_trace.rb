# frozen_string_literal: true

require 'json'
require 'time'

module Sulinecad
  # 生成依据记录：每次生成时把「触发条件、实际数值、板件来源」写进柜体实例属性。
  #
  # 两个用途：
  #   1. 排查：点选柜体就能看到每块板由哪条规则生成、当时的判断值是什么。
  #   2. L2 训练：纠正报告里的 diff 能对应到具体规则来源，从「生成 → 纠正」
  #      的两份记录里提取可学习的数值条件，而不是只靠最终结果反推。
  #
  # 记录挂在实例属性 sulinecad/generation_trace 上，随模型保存，不进案例库，
  # 不影响公开仓库（公开版也能生成记录，但模型文件是私有的）。
  module GenerationTrace
    DICT = 'sulinecad'
    KEY = 'generation_trace'

    class << self
      # 开始一次生成记录。context 至少包含 method（case/template/rules）。
      def start(context = {})
        @trace = {
          'version' => (Sulinecad.const_defined?(:VERSION, false) ? Sulinecad::VERSION : nil),
          'generated_at' => Time.now.iso8601,
          'context' => stringify(context),
          'boards' => [],
          'decisions' => [],
          'rules' => []
        }
      end

      def active?
        !@trace.nil?
      end

      # 记录一块板：bounds_mm 为 [x0,y0,z0,x1,y1,z1]，source 为代码位置。
      def board(name, bounds_mm, source = nil)
        return unless active?
        @trace['boards'] << {
          'name' => name.to_s,
          'bounds_mm' => Array(bounds_mm).map { |v| v.to_f.round(2) },
          'source' => source.to_s
        }
      end

      # 记录一条判定：rule 为规则标识，values 为当时的实际数值。
      def decision(rule, values = {}, boards = [])
        return unless active?
        @trace['decisions'] << {
          'rule' => rule.to_s,
          'values' => stringify(values),
          'boards' => Array(boards)
        }
      end

      # 已记录的板件数量，用来给一条规则圈定它生成的板件范围。
      def board_count
        active? ? @trace['boards'].length : 0
      end

      # 记录一条可解释的板件规则：一句话说明 + 实际判断值 + 引用的几何参照
      # + 本次生成的板件（board_range 为 board 索引的 [first, last]）。
      # 面板点中这些板时可以直接显示 text，而不是只给代码行号。
      def rule(id, text, values: {}, refs: {}, board_range: nil)
        return unless active?
        entry = {
          'rule' => id.to_s,
          'text' => text.to_s,
          'values' => stringify(values),
          'refs' => stringify(refs)
        }
        if board_range
          first, last = Array(board_range).map { |v| v.to_i }
          if last >= first
            entry['board_indices'] = (first..last).to_a
            entry['boards'] = @trace['boards'][first..last].to_a.map { |board| board['name'] }
          end
        end
        @trace['rules'] << entry
        entry
      end

      def context_merge(hash)
        @trace['context'].merge!(stringify(hash)) if active?
      end

      # 结束记录并返回完整数据（不写属性）。
      def finish
        trace = @trace
        @trace = nil
        trace
      end

      # 把当前记录写到柜体实例属性上。
      def attach(instance, extra = {})
        return nil unless instance && active?
        trace = finish
        trace.merge!(stringify(extra))
        instance.set_attribute(DICT, KEY, JSON.generate(trace))
        begin
          Sulinecad::DebugLog.log("generation_trace: attached boards=#{trace['boards'].length} " \
                                  "method=#{trace['context']['method']}")
        rescue StandardError
          nil
        end
        trace
      end

      # 从实例读回记录（返回 Hash 或 nil）。
      def read(instance)
        return nil unless instance
        raw = instance.get_attribute(DICT, KEY)
        return nil unless raw.is_a?(String) && !raw.empty?
        JSON.parse(raw)
      rescue StandardError
        nil
      end

      # 给面板/控制台用的可读摘要。
      def summary(instance)
        trace = read(instance)
        return '暂无生成记录' unless trace
        ctx = trace['context'] || {}
        lines = ["v#{trace['version']} @ #{trace['generated_at']}",
                 "方式=#{ctx['method'] || '?'} 案例=#{ctx['case_id'] || '-'}" \
                 " 线框=#{ctx['source_name'] || '-'}"]
        lines << "板件 #{Array(trace['boards']).length} 块："
        Array(trace['boards']).each do |b|
          name = b['name'].to_s.empty? ? '(空名)' : b['name']
          lines << "  #{name} #{b['bounds_mm'].inspect} ← #{b['source']}"
        end
        Array(trace['decisions']).each do |d|
          lines << "判定 #{d['rule']}: #{d['values'].inspect}"
        end
        Array(trace['rules']).each do |r|
          lines << "规则 #{r['rule']}: #{r['text']}"
          lines << "  值=#{r['values'].inspect}"
          lines << "  参照=#{r['refs'].inspect}"
          lines << "  板=#{Array(r['boards']).inspect}" if r['boards']
        end
        if ctx['case_match'].is_a?(Hash)
          lines << case_match_conclusion(ctx)
          lines.concat(case_match_lines(ctx['case_match']))
        end
        lines.join("\n")
      end

      # 案例匹配用到的原因中文名；未知原因原样显示。
      REASON_TEXT = {
        'hit' => '命中',
        'enabled_cases' => '启用案例',
        'signature_empty' => '线框签名为空',
        'no_exact_signature' => '无精确签名',
        'settings_mismatch' => '设置不一致',
        'replay_failed' => '深度重算失败',
        'topology' => '拓扑不同',
        'column_signature' => '列结构不同',
        'thickness' => '板厚不同',
        'type_template' => '类型模板不兼容',
        'template_missing' => '缺少模板',
        'no_template_or_relations' => '无模板/参数关系',
        'disabled' => '已停用',
        'no_candidate' => '无候选',
        'single_column_not_applicable' => '单列模板不适用',
        'no_case_for_type' => '该柜型无案例',
        'global_library' => '回退全库',
        'topology_or_column_signature_unavailable' => '结构签名不可用',
        'column_signature_unavailable' => '列签名为空'
      }.freeze

      def case_match_conclusion(context)
        if context['method'] == 'case'
          "结论：命中案例 #{context['case_id']}（#{context['matched_by'] || 'signature'}）"
        else
          '结论：未命中案例，已用基础规则'
        end
      end

      def case_match_lines(match)
        attempts = Array(match['attempts'])
        return ['案例匹配：无记录'] if attempts.empty?
        type = match['cabinet_type'].to_s
        lines = ["案例匹配（柜型=#{type.empty? ? '-' : type}）："]
        attempts.each do |attempt|
          target = attempt['source_name'].to_s
          target = "id=#{attempt['case_id']}" if target.empty? && attempt['case_id']
          target = " #{target}" unless target.empty?
          details = attempt['details']
          detail_text = details.is_a?(Hash) && !details.empty? ? " #{details.inspect}" : ''
          lines << "  #{attempt['stage']}#{target}: #{reason_text(attempt['reason'])}#{detail_text}"
        end
        lines
      end

      def reason_text(reason)
        parts = reason.to_s.split('+')
        return '未知' if parts.empty?
        parts.map { |part| REASON_TEXT[part] || part }.join(' + ')
      end

      private

      def stringify(hash)
        hash.each_with_object({}) { |(key, value), out| out[key.to_s] = value }
      end
    end
  end
end
