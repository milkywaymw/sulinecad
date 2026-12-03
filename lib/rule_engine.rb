# frozen_string_literal: true

require 'json'
require 'time'
require 'fileutils'
require_relative 'board_relations'
require_relative 'debug_log'
require_relative 'settings'

module Sulinecad
  # 规则数据表：把「条件 → 决策 / 板件」从 Ruby 代码搬到 JSON。
  #
  # 代码只负责算特征和锚点数值，规则表负责判断和选择；这样 L2 学到的规则
  # 可以只改 JSON，不需要 AI 改代码，审核和回滚也只是看一行 diff。
  #
  # 当前支持两类规则：
  #   type: 'set'       满足条件时返回指定锚点值（替代代码里的三元判断）
  #   type: 'add_board' 满足条件时追加一块板（几何用锚点表达式描述）
  module RuleEngine
    SCHEMA_VERSION = 1
    COORD_FIELDS = %w[x0 x1 y0 y1 z0 z1].freeze
    # 板件选择器按坐标筛板时的容差：0.5mm，够吸收签名取整误差。
    BOARD_MATCH_TOLERANCE = 0.5 / 25.4

    class << self
      attr_writer :path, :context

      def path
        @path || File.expand_path('../sulinecad_rules.json', __dir__)
      end

      # CabinetBuilder 在 build 期间放入特征 / 锚点，add_box 据此应用 set_field 规则。
      def context
        @context
      end

      def clear_context
        @context = nil
      end

      def load
        return { 'rules' => [] } unless File.exist?(path)
        data = JSON.parse(File.read(path, encoding: 'UTF-8'))
        return { 'rules' => [] } unless data.is_a?(Hash) && data['rules'].is_a?(Array)

        data
      rescue StandardError => e
        warn "Sulinecad: 规则表读取失败 (#{e.message})，忽略规则"
        { 'rules' => [] }
      end

      def rules
        load['rules'].select { |rule| rule['enabled'] != false }
      end

      # 取一条 set 规则的值；规则缺失 / 停用 / 条件不满足时返回 default。
      def value(id, features, anchors, default: nil)
        rule = rules.find { |item| item['id'].to_s == id.to_s && item['type'].to_s == 'set' }
        return default if rule.nil? || !match?(rule['when'], features)

        expression = fetch(rule['set'], 'value')
        expression = rule['set'].values.first if expression.nil? && rule['set'].is_a?(Hash)
        evaluated = Sulinecad::BoardRelations.evaluate(expression, anchors, thickness_of(anchors))
        evaluated.nil? ? default : evaluated
      end

      # 取满足条件的 add_board 规则，返回板件几何清单（英寸，与 add_box 一致）。
      # ids 用于只取当前代码位置对应的规则，避免一条规则被多处重复执行。
      def boards(features, anchors, ids: nil)
        rules.select { |rule| rule['type'].to_s == 'add_board' }
             .select { |rule| ids.nil? || Array(ids).map(&:to_s).include?(rule['id'].to_s) }
             .select { |rule| match?(rule['when'], features) }
             .filter_map { |rule| board_from(rule['board'], anchors) }
      end

      # 按顺序取第一个命中的 set 规则，用于多级三元判断；都不命中用 default。
      def choose(ids, features, anchors, default: nil)
        Array(ids).each do |id|
          rule = rules.find { |item| item['id'].to_s == id.to_s && item['type'].to_s == 'set' }
          next if rule.nil? || !match?(rule['when'], features)

          expression = fetch(rule['set'], 'value')
          expression = rule['set'].values.first if expression.nil? && rule['set'].is_a?(Hash)
          value = Sulinecad::BoardRelations.evaluate(expression, anchors, thickness_of(anchors))
          return value unless value.nil?
        end
        default
      end

      # 应用 set_field 规则：按板件选择器匹配，按规则里的字段表达式改写坐标。
      # coords 顺序与 add_box 一致：[x0, x1, y0, y1, z0, z1]。
      # 没有上下文、没有匹配规则时原样返回，保证零影响。
      #
      # 选择器（rule['board']）支持三种写法，可组合：
      #   { "name": "横向板" }                       板名
      #   { "name": "横向板", "nth": 2 }             同名板里第 2 块（按生成顺序）
      #   { "name": "横向板", "where": [...] }       按板自身坐标筛，值是锚点表达式
      # `nth` 依赖生成顺序，优先用 `where`。
      def apply_fields(name, coords, active_context = nil)
        return coords if active_context.nil?

        features = fetch(active_context, 'features') || {}
        anchors = fetch(active_context, 'anchors') || {}
        ordinal = next_ordinal(active_context, name)
        result = coords.dup
        rules.select { |rule| rule['type'].to_s == 'set_field' }
             .select { |rule| board_matches?(rule['board'], name, coords, anchors, ordinal) }
             .select { |rule| match?(rule['when'], features) }
             .each do |rule|
          thickness = thickness_of(anchors)
          rule['fields'].each do |field, expression|
            index = COORD_FIELDS.index(field.to_s)
            next if index.nil?

            value = Sulinecad::BoardRelations.evaluate(expression, anchors, thickness)
            result[index] = value unless value.nil?
          end
        end
        result
      end

      # 把 L2 学习结果转成规则候选行（默认停用）。不写正式规则表，避免自动生效。
      def propose_from_learning(learning, dir = Settings.cache_dir)
        candidates = Array(fetch(learning, 'rules'))
        proposals = candidates.each_with_index.map do |candidate, index|
          proposal(candidate, index)
        end.compact
        {
          'schema' => SCHEMA_VERSION,
          'generated_at' => Time.now.iso8601,
          'source' => 'L2Trainer learning',
          'note' => '候选规则默认 enabled=false；人工确认后再复制到 sulinecad_rules.json 并置为 true。',
          'rules' => proposals
        }
      end

      def write_proposals(data, dir = Settings.cache_dir)
        FileUtils.mkdir_p(dir)
        path = File.join(dir, "rule_proposals_#{Time.now.strftime('%Y%m%d_%H%M%S')}.json")
        File.write(path, JSON.pretty_generate(data), encoding: 'UTF-8')
        DebugLog.log("RuleEngine proposals written #{path}")
        path
      end

      # 学习完成后自动筛选高频候选，写成待审文件。没有达标候选时不落文件，
      # 避免缓存目录堆满空文件。候选一律 enabled=false，人工确认才生效。
      def auto_review(learning, min_count: 3, min_confidence: 'medium', write: true,
                      dir: Settings.cache_dir)
        rank = { 'low' => 0, 'medium' => 1, 'high' => 2 }
        threshold = rank.fetch(min_confidence.to_s, 1)
        all = Array(fetch(learning, 'rules'))
        qualified = all.select do |rule|
          rule['count'].to_i >= min_count &&
            rank.fetch(rule['confidence'].to_s, 0) >= threshold
        end
        if qualified.empty?
          DebugLog.log("RuleEngine auto_review: no rule meets >=#{min_count} / #{min_confidence}")
          return nil
        end

        data = propose_from_learning({ 'rules' => qualified }, dir)
        # 有些候选（加板/删板）没有字段可改，转换后会被过滤掉；按实际生成数统计。
        return nil if data['rules'].empty?

        data['review'] = {
          'min_count' => min_count,
          'min_confidence' => min_confidence,
          'qualified' => data['rules'].length,
          'matched' => qualified.length,
          'total' => all.length
        }
        return data unless write

        path = write_review(data, dir)
        DebugLog.log("RuleEngine auto_review wrote #{path} (#{qualified.length} candidates)")
        data['path'] = path
        data
      end

      def write_review(data, dir = Settings.cache_dir)
        FileUtils.mkdir_p(dir)
        path = File.join(dir, "rule_review_#{Time.now.strftime('%Y%m%d_%H%M%S')}.json")
        File.write(path, JSON.pretty_generate(data), encoding: 'UTF-8')
        path
      end

      # 条件求值：支持 all / any / not 和 f/op/v 三元组。
      def match?(condition, features)
        return true if condition.nil?
        return false unless condition.is_a?(Hash)

        if condition.key?('all')
          return Array(condition['all']).all? { |child| match?(child, features) }
        end
        if condition.key?('any')
          return Array(condition['any']).any? { |child| match?(child, features) }
        end
        if condition.key?('not')
          return !match?(condition['not'], features)
        end

        actual = fetch(features, fetch(condition, 'f').to_s)
        compare(actual, fetch(condition, 'op').to_s, fetch(condition, 'v'))
      end

      private

      # 把 L2 的一条学习结果转成停用的 set_field 候选。
      # 字段优先用 L2 归纳出的锚点表达式（candidate['anchored']），
      # 归纳不出跨尺寸关系时才退回样本实测毫米的 fixed(...)，并标记需人工复核。
      def proposal(candidate, index)
        pattern = candidate['pattern'].to_s
        parts = pattern.split(':', 3)
        name = parts[1].to_s
        name = '' if name == '(空名)'
        fields = fields_from(candidate['field_changes'])
        return nil if fields.empty?

        anchored = fetch(candidate, 'anchored')
        anchored = {} unless anchored.is_a?(Hash)
        anchored.each do |field, expression|
          key = field.to_s
          next unless fields.key?(key)
          next if expression.to_s.empty?

          fields[key] = expression.to_s
        end
        fixed = fields.keys.reject { |field| anchored.key?(field) }
        selector = board_selector(candidate, name)

        conditions = fetch(candidate, 'conditions')
        tests = conditions.is_a?(Hash) ? conditions.filter_map do |key, value|
          next if value.is_a?(Array)

          { 'f' => key.to_s, 'op' => 'eq', 'v' => value }
        end : []
        {
          'id' => "l2_#{index + 1}",
          'type' => 'set_field',
          'enabled' => false,
          'when' => tests.empty? ? nil : { 'all' => tests },
          'board' => selector,
          'fields' => fields,
          'source' => candidate['sources'],
          'confidence' => candidate['confidence'],
          'count' => candidate['count'],
          'note' => proposal_note(candidate['count'], fixed)
        }
      end

      def proposal_note(count, fixed)
        base = "由 L2 从 #{count} 个样本归纳。"
        return base + '字段已归纳成锚点表达式，启用前仍需回归验证。' if fixed.empty?

        base + "其中 #{fixed.join('/')} 没能归纳成锚点，仍是实测固定值，需人工改成表达式后再启用。"
      end

      # 选择器默认按板名；L2 样本带 board_id / 位置时用 where 精确到单块板，
      # 避免一个柜里多块同名板被一起改。
      def board_selector(candidate, name)
        selector = { 'name' => name }
        where = Array(fetch(candidate, 'board_where')).select { |item| item.is_a?(Hash) }
        selector['where'] = where unless where.empty?
        nth = fetch(candidate, 'board_nth')
        selector['nth'] = nth.to_i unless nth.nil?
        selector
      end

      def fields_from(changes)
        return {} unless changes.is_a?(Hash)

        changes.each_with_object({}) do |(field, pair), out|
          to = if pair.is_a?(Array)
                 pair[1]
               elsif pair.is_a?(Hash)
                 fetch(pair, 'to')
               else
                 pair
               end
          next if to.nil?

          out[field.to_s] = format('fixed(%.4f)', to.to_f / 25.4)
        end
      end

      # 同名板按生成顺序编号，从 1 开始。计数存在规则上下文里，
      # 每次生成由 CabinetBuilder 重建上下文，因此不会跨柜累计。
      def next_ordinal(context, name)
        counters = (context['board_counts'] ||= {})
        key = name.to_s
        counters[key] = counters[key].to_i + 1
        counters[key]
      end

      # 板件选择器匹配。空选择器不匹配任何板，避免规则误伤全柜。
      def board_matches?(spec, name, coords, anchors, ordinal)
        return false unless spec.is_a?(Hash)

        wanted = spec['name'].to_s
        nth = spec['nth']
        conditions = Array(spec['where'])
        return false if wanted.empty? && nth.nil? && conditions.empty?
        return false unless wanted.empty? || wanted == name.to_s
        return false if !nth.nil? && nth.to_i != ordinal

        conditions.all? { |condition| face_matches?(condition, coords, anchors) }
      end

      # 用板件自己的坐标比较锚点表达式，实现「只改某一块同名板」。
      def face_matches?(condition, coords, anchors)
        return false unless condition.is_a?(Hash)

        index = COORD_FIELDS.index(fetch(condition, 'field').to_s)
        return false if index.nil?

        expected = Sulinecad::BoardRelations.evaluate(
          fetch(condition, 'value'), anchors, thickness_of(anchors)
        )
        return false if expected.nil?

        actual = coords[index].to_f
        tolerance = BOARD_MATCH_TOLERANCE
        case fetch(condition, 'op').to_s
        when 'eq', '==' then (actual - expected).abs <= tolerance
        when 'ne', '!=' then (actual - expected).abs > tolerance
        when 'gt', '>' then actual > expected + tolerance
        when 'gte', '>=' then actual >= expected - tolerance
        when 'lt', '<' then actual < expected - tolerance
        when 'lte', '<=' then actual <= expected + tolerance
        else false
        end
      end

      def compare(actual, op, expected)
        case op
        when 'eq', '=='
          equal_value?(actual, expected)
        when 'ne', '!='
          !equal_value?(actual, expected)
        when 'gt', '>'
          actual.to_f > expected.to_f
        when 'gte', '>='
          actual.to_f >= expected.to_f
        when 'lt', '<'
          actual.to_f < expected.to_f
        when 'lte', '<='
          actual.to_f <= expected.to_f
        when 'truthy'
          !!actual
        when 'falsy'
          !actual
        else
          false
        end
      end

      def equal_value?(actual, expected)
        return actual.to_s == expected.to_s if expected.is_a?(String) && actual.is_a?(String)
        return actual == expected if actual == true || actual == false || expected == true || expected == false

        actual.to_f == expected.to_f
      end

      def board_from(spec, anchors)
        return nil unless spec.is_a?(Hash)

        thickness = thickness_of(anchors)
        board = { 'name' => spec['name'].to_s }
        %w[x0 x1 y0 y1 z0 z1].each do |face|
          value = Sulinecad::BoardRelations.evaluate(spec[face], anchors, thickness)
          return nil if value.nil?

          board[face] = value
        end
        board
      end

      def thickness_of(anchors)
        value = fetch(anchors, 't')
        value && value.to_f.positive? ? value.to_f : Sulinecad::BoardRelations::DEFAULT_THICKNESS
      end

      def fetch(hash, key)
        return nil unless hash.respond_to?(:[])

        value = hash[key]
        return value unless value.nil?

        value = hash[key.to_sym]
        return value unless value.nil?

        hash[key.to_s]
      end
    end
  end
end
