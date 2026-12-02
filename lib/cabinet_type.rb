# frozen_string_literal: true

module Sulinecad
  # 柜类型语义：从块名里取「柜类型」前缀，例如
  #   衣柜_2026-12-02-12-52-11#3   -> 衣柜
  #   衣柜-开放_2026-12-02-12-52   -> 衣柜-开放
  #   书桌_2026-12-02-12-41-53#4   -> 书桌
  #   床头柜_2026-12-02-13-28-19   -> 床头柜
  # 匿名块（AutoCAD 的 A$.../A_...、SketchUp 的 组/组件/新块）不算柜类型。
  #
  # 约定：块名 =「柜类型」+ 分隔符 + 其余信息（时间戳/门数/备注）。
  # 类型可以带子类型（用 - 连接），遇到以数字开头的片段（时间戳、门数、序号）
  # 就停止，所以 衣柜_2026-... 得到 衣柜，衣柜-开放_2026-... 得到 衣柜-开放。
  module CabinetType
    # AutoCAD 匿名块与 SketchUp 自动命名，不能当柜类型。
    ANONYMOUS = /\A(A\$|A_|新块|组|组件|Group|Component|DWG)/i
    SEPARATORS = /[_\-\s#]+/
    DIGIT_START = /\A\d/

    class << self
      # 从单个名字提取柜类型；匿名/空名字返回 nil。
      def from_name(name)
        text = name.to_s.strip
        return nil if text.empty?
        # 去掉 SketchUp 复制块后缀 #1/#2，避免把序号当成类型。
        text = text.sub(/#\d+\z/, '')
        return nil if text.match?(ANONYMOUS)

        type = text.split(SEPARATORS).reject(&:empty?).take_while { |token| !token.match?(DIGIT_START) }
        type = type.join('-')
        type.empty? ? nil : type
      end

      # 类型匹配候选：先精确子类型，再去掉尾部序号，最后回退基础类型。
      #   衣柜-开放 -> [衣柜-开放, 衣柜]
      #   书桌2    -> [书桌2, 书桌]
      #   衣柜      -> [衣柜]
      def type_candidates(type)
        text = type.to_s.strip
        return [] if text.empty?

        list = [text]
        stripped = text.sub(/\d+\z/, '').sub(/[-_]+\z/, '')
        list << stripped if !stripped.empty? && !list.include?(stripped)
        base = text.split('-', 2).first.to_s.strip
        list << base if !base.empty? && !list.include?(base)
        list
      end

      # 从线框实体（组件/组）提取柜类型：先看自身块名，再递归找嵌套块名。
      # DWG 导入后最外层常是文件名包装块，真正的柜类型在嵌套块里。
      def from_entity(entity)
        return nil if entity.nil?
        candidates = []
        collect_names(entity, candidates, {})
        candidates.each do |name|
          type = from_name(name)
          return type if type
        end
        nil
      end

      private

      def collect_names(entity, acc, seen)
        return unless container?(entity)
        return if seen[entity.object_id]

        seen[entity.object_id] = true
        acc << entity.definition.name.to_s
        entity.definition.entities.each { |child| collect_names(child, acc, seen) }
      end

      def container?(entity)
        entity.is_a?(Sketchup::ComponentInstance) || entity.is_a?(Sketchup::Group)
      end
    end
  end
end
