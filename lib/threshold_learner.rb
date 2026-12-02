# frozen_string_literal: true

require 'json'
require 'time'

module Sulinecad
  # L2 参数学习：从人工纠正样本里学出规则判断所用的数字阈值。
  #
  # 只学数字，不学几何：几何仍由 CabinetBuilder 计算，保证板厚/深度/离地高度
  # 永远正确。输出是一个可解释、可手动覆盖的阈值配置，
  # 解决「案例库只能同尺寸、换尺寸就回放失败」的局限。
  #
  # 样本来源：案例库里每个案例的 features（线框特征）+ boards（人工纠正结果）。
  # 对每条横线，若案例里有一块横板覆盖它 → 正例（应判为通宽），否则负例。
  # 取正例最小值和负例最大值的中点作为阈值；若两类不可分则保持默认值，
  # 避免样本不足时过拟合。
  module ThresholdLearner
    DEFAULTS = {
      'wide_ratio' => 0.8,  # 横线跨度 >= 外宽 * 此值 → 通宽
      'full_ratio' => 0.9   # 局部横板排除 / 开间判定比例
    }.freeze

    LABELS = {
      'wide_ratio' => '通宽横线跨度比例',
      'full_ratio' => '局部横板/开间判定比例'
    }.freeze

    class << self
      attr_writer :path

      def path
        @path || File.expand_path('../sulinecad_thresholds.json', __dir__)
      end

      # 返回完整配置（含 thresholds、样本计数等元信息）。
      def load
        return { 'thresholds' => {} } unless File.exist?(path)
        data = JSON.parse(File.read(path, encoding: 'UTF-8'))
        return { 'thresholds' => {} } unless data.is_a?(Hash) && data['thresholds'].is_a?(Hash)
        data
      rescue StandardError => e
        warn "Sulinecad: 阈值配置读取失败 (#{e.message})，使用默认值"
        { 'thresholds' => {} }
      end

      # 临时覆盖阈值（试算对比用）：只在 block 内生效，结束后恢复。
      def with_override(values)
        previous = @override
        @override = (values || {}).each_with_object({}) do |(key, value), out|
          out[key.to_s] = value
        end
        yield
      ensure
        @override = previous
      end

      # 规则从这里取阈值：临时覆盖 > 学习结果 > 默认值。
      def get(name)
        key = name.to_s
        return @override[key].to_f if @override && @override.key?(key)
        value = (load['thresholds'] || {})[key]
        return DEFAULTS.fetch(key) unless value
        value.to_f
      end

      def save(thresholds, meta = {})
        data = {
          'schema' => 1,
          'thresholds' => thresholds,
          'labels' => LABELS,
          'updated_at' => Time.now.iso8601
        }.merge(meta)
        File.write(path, JSON.pretty_generate(data), encoding: 'UTF-8')
        data
      end

      def clear
        File.delete(path) if File.exist?(path)
      end

      # 清除试算用的临时覆盖（重载时调用，避免残留）。
      def clear_override
        @override = nil
      end

      # samples: [{ name: 'wide_ratio', value: 0.85, positive: true }, ...]
      # positive 类应 >= 阈值，negative 类应 < 阈值。
      # 取两类边界的中点；不可分返回 nil（调用方保留默认值）。
      def fit(samples)
        positive = samples.select { |sample| sample[:positive] }.map { |sample| sample[:value].to_f }
        negative = samples.reject { |sample| sample[:positive] }.map { |sample| sample[:value].to_f }
        return nil if positive.empty? || negative.empty?
        low = positive.min
        high = negative.max
        return nil if low <= high
        ((low + high) / 2.0).round(4)
      end

      # 从案例库批量学习。cases: CaseLibrary.load['cases']。
      def learn(cases)
        grouped = Hash.new { |hash, key| hash[key] = [] }
        Array(cases).each do |case_data|
          samples_from_case(case_data).each { |sample| grouped[sample[:name]] << sample }
        end
        fitted = {}
        grouped.each do |name, samples|
          value = fit(samples)
          fitted[name] = value unless value.nil?
        end
        meta = { 'sample_counts' => grouped.transform_values(&:length) }
        save(fitted, meta)
        fitted
      end

      # 从单个案例反推 wide_ratio 样本。
      # 一条横线若被案例里某块横板覆盖（z 接近、x 范围覆盖），正例；否则负例。
      def samples_from_case(case_data)
        features = case_data['features'] || {}
        boards = Array(case_data['boards'])
        tolerance = 8.0
        Array(features['horizontal_lines']).filter_map do |line|
          ratio = line['ratio'].to_f
          next if ratio <= 0

          y = line['y'].to_f
          span = line['x1'].to_f - line['x0'].to_f
          covered = boards.any? do |board|
            next false unless (board['z0'].to_f - y).abs <= tolerance ||
                              (board['z1'].to_f - y).abs <= tolerance

            board_span = board['x1'].to_f - board['x0'].to_f
            board_span >= span - tolerance &&
              board['x0'].to_f <= line['x0'].to_f + tolerance &&
              board['x1'].to_f >= line['x1'].to_f - tolerance
          end
          { name: 'wide_ratio', value: ratio, positive: covered }
        end
      end
    end
  end
end
