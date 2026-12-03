# frozen_string_literal: true

require 'json'

module Sulinecad
  # 规则候选的回归验证：逐板对比两份「来源 → 板件清单」快照。
  #
  # 快照由回归 dump 生成（同一模型、同一设置、不同规则表各跑一遍），
  # 这里只做纯数据比较，不需要 SketchUp，也不改模型：
  #   before = RuleValidator.load_dump('regression_before.json')
  #   after  = RuleValidator.load_dump('regression_after.json')
  #   result = RuleValidator.compare(before, after, allow: ['A_C4b97ded1.dwg'])
  #   result.ok?  # 除白名单外零差异才算通过
  #
  # 只比板件数量是不够的：这里逐块比名称、材质和六个面，位置差 0.01mm 也算变化。
  module RuleValidator
    Result = Struct.new(:changed, :added_sources, :removed_sources, :unexpected,
                        :allowed, keyword_init: true) do
      # 只有「同一来源的板件变了」才算退化。来源集合由模型决定，
      # 模型里增删了 DWG 只是换了输入，报告里提示但不判失败。
      def ok?
        unexpected.empty?
      end
    end

    class << self
      def load_dump(path)
        data = JSON.parse(File.read(path.to_s, encoding: 'UTF-8'))
        raise ArgumentError, "回归快照不是对象：#{path}" unless data.is_a?(Hash)

        data
      end

      # baseline / candidate: { '来源名' => [板件, ...] }
      # allow: 允许变化的来源（本次要修的那个），其余来源有任何差异都算退化。
      def compare(baseline, candidate, allow: [])
        base = normalize(baseline)
        cand = normalize(candidate)
        allowed = Array(allow).map(&:to_s)

        changed = (base.keys & cand.keys).sort.filter_map do |source|
          next if base[source] == cand[source]

          {
            'source' => source,
            'before' => base[source].length,
            'after' => cand[source].length,
            'removed' => base[source] - cand[source],
            'added' => cand[source] - base[source]
          }
        end

        unexpected = changed.map { |item| item['source'] } - allowed
        Result.new(
          changed: changed,
          added_sources: (cand.keys - base.keys).sort,
          removed_sources: (base.keys - cand.keys).sort,
          unexpected: unexpected,
          allowed: changed.map { |item| item['source'] } & allowed
        )
      end

      # 人类可读的验证报告；CI / 命令行直接打印这个。
      def report(result)
        lines = []
        lines << "来源总数变化：+#{result.added_sources.length} / -#{result.removed_sources.length}"
        result.added_sources.each { |source| lines << "  WARN 新来源 #{source}" }
        result.removed_sources.each { |source| lines << "  WARN 来源不在本次快照里 #{source}" }
        lines << "变化来源：#{result.changed.length}（允许 #{result.allowed.length}，意外 #{result.unexpected.length}）"
        result.changed.each do |item|
          mark = result.unexpected.include?(item['source']) ? 'FAIL' : 'OK  '
          lines << "  #{mark} #{item['source']}: #{item['before']} -> #{item['after']} 块"
          item['removed'].first(5).each { |board| lines << "       - #{board.inspect}" }
          item['added'].first(5).each { |board| lines << "       + #{board.inspect}" }
          extra = item['removed'].length + item['added'].length - 10
          lines << "       …另有 #{extra} 条差异" if extra.positive?
        end
        lines << (result.ok? ? 'PASS 回归通过' : "FAIL 意外变化：#{result.unexpected.join(', ')}")
        lines.join("\n")
      end

      private

      # 快照里板件可能是数组或对象，统一成数组，比较时不受键顺序影响。
      def normalize(dump)
        dump.each_with_object({}) do |(source, boards), out|
          out[source.to_s] = Array(boards).map { |board| board_key(board) }.sort_by(&:to_s)
        end
      end

      def board_key(board)
        return board unless board.is_a?(Hash)

        %w[name material x0 y0 z0 x1 y1 z1].map { |key| board[key] }
      end
    end
  end
end
