# frozen_string_literal: true

module Sulinecad
  # 纠正报告的离线分析：把 diff 分成「参数 / 外观 / 结构」三类，
  # 并把结构差异整理成可读的规则候选。纯数据，不依赖 SketchUp。
  #
  # 目的不是自动生成规则，而是先把纠正报告清洗成可信的输入：
  # - 柜深变化、改名、换材质不应该被当成结构规则；
  # - 只有 missing / extra / 几何变更才是规则候选；
  # - 方向（generated / corrected）由 CorrectionReport 结合重新生成结果判定。
  module CorrectionAnalyzer
    PARAMETER_FIELDS = %w[y0 y1].freeze
    COSMETIC_FIELDS = %w[name material].freeze

    class << self
      # report 可以是导出的完整报告 Hash，也可以只传 diff 数组。
      def analyze(report)
        diff = if report.is_a?(Array)
                 report
               else
                 fetch(report, :diff) || []
               end
        settings = report.is_a?(Array) ? {} : (fetch(report, :settings) || {})
        classify(diff, settings)
      end

      def classify(diff, _settings = {})
        depth = uniform_depth_delta(diff)
        result = { parameter: [], cosmetic: [], structural: [], depth_delta: depth }
        diff.each do |entry|
          case type_of(entry)
          when 'missing', 'extra'
            result[:structural] << normalize(entry)
          when 'changed'
            fields = change_fields(entry)
            if !fields.empty? && fields.all? { |field| COSMETIC_FIELDS.include?(field) }
              result[:cosmetic] << normalize(entry)
            elsif depth && depth_only_change?(entry, depth)
              result[:parameter] << normalize(entry)
            else
              result[:structural] << normalize(entry)
            end
          else
            result[:structural] << normalize(entry)
          end
        end
        result[:counts] = {
          total: diff.length,
          parameter: result[:parameter].length,
          cosmetic: result[:cosmetic].length,
          structural: result[:structural].length
        }
        result[:rule_candidates] = rule_candidates(result[:structural])
        result[:patterns] = result[:rule_candidates]
                                .group_by { |candidate| candidate[:pattern] }
                                .transform_values(&:length)
        result
      end

      # 所有「只改 y0/y1、且位移一致」的变更若位移相同，说明是整体柜深变化。
      # 需要至少两个板件一致，避免把单块板挪位误判成柜深。
      def uniform_depth_delta(diff)
        deltas = diff.filter_map do |entry|
          next unless type_of(entry) == 'changed'

          fields = change_fields(entry)
          next if fields.empty? || !fields.all? { |field| PARAMETER_FIELDS.include?(field) }

          entry_deltas = (fetch(entry, :changes) || []).filter_map { |change| delta(change) }
          next if entry_deltas.empty?
          next unless entry_deltas.all? { |value| (value - entry_deltas.first).abs <= 0.5 }

          entry_deltas.first
        end
        return nil if deltas.length < 2
        return nil unless deltas.all? { |value| (value - deltas.first).abs <= 0.5 }

        deltas.first
      end

      def summarize(analysis)
        counts = analysis[:counts] || {}
        parts = ["结构 #{counts[:structural].to_i}", "外观 #{counts[:cosmetic].to_i}",
                 "参数 #{counts[:parameter].to_i}"]
        if analysis[:depth_delta]
          parts << format('柜深 %+.1fmm', analysis[:depth_delta])
        end
        parts.join(' / ')
      end

      private

      def rule_candidates(structural)
        structural.map do |entry|
          action = entry[:type].to_s
          name = entry[:name].to_s
          if action == 'changed'
            fields = (entry[:fields] || []).join(',')
            { action: 'change', name: name, fields: fields,
              pattern: "~#{display_name(name)} (#{fields})" }
          else
            board = entry[:board] || {}
            x0 = number(board, :x0)
            x1 = number(board, :x1)
            z0 = number(board, :z0)
            z1 = number(board, :z1)
            sign = action == 'missing' ? '+' : '-'
            { action: action == 'missing' ? 'add' : 'remove', name: name,
              x0: x0, z0: z0, x1: x1, z1: z1,
              pattern: "#{sign}#{display_name(name)} @ x#{fmt(x0)}..#{fmt(x1)} / z#{fmt(z0)}..#{fmt(z1)}" }
          end
        end
      end

      def normalize(entry)
        {
          type: type_of(entry),
          name: (fetch(entry, :name) || '').to_s,
          board: fetch(entry, :board),
          changes: fetch(entry, :changes),
          fields: change_fields(entry)
        }
      end

      def depth_only_change?(entry, depth)
        fields = change_fields(entry)
        return false if fields.empty?
        return false unless fields.all? { |field| PARAMETER_FIELDS.include?(field) }

        (fetch(entry, :changes) || []).all? do |change|
          value = delta(change)
          !value.nil? && (value - depth).abs <= 0.5
        end
      end

      def type_of(entry)
        (fetch(entry, :type) || '').to_s
      end

      def change_fields(entry)
        (fetch(entry, :changes) || []).map { |change| field_of(change).to_s }
      end

      def field_of(change)
        (fetch(change, :field) || '').to_s
      end

      def delta(change)
        return nil if change.nil?

        from = fetch(change, :from)
        to = fetch(change, :to)
        return nil if from.nil? || to.nil?

        to.to_f - from.to_f
      end

      def number(board, key)
        value = fetch(board, key)
        value.nil? ? nil : value.to_f
      end

      def fmt(value)
        value.nil? ? '?' : format('%.1f', value)
      end

      def display_name(name)
        name.empty? ? '(空名)' : name
      end

      def fetch(hash, key)
        return nil unless hash.respond_to?(:[])

        value = hash[key]
        return value unless value.nil?

        value = hash[key.to_s]
        return value unless value.nil?

        hash[key.to_sym]
      end
    end
  end
end
