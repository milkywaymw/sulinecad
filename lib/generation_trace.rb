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
          'decisions' => []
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
        lines.join("\n")
      end

      private

      def stringify(hash)
        hash.each_with_object({}) { |(key, value), out| out[key.to_s] = value }
      end
    end
  end
end
