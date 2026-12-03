# frozen_string_literal: true

require_relative 'cabinet_type'

module Sulinecad
  # 识别「CAD 线框来源」组件。
  #
  # 早期按定义名含 dwg 识别（DWG 导入后根定义名是文件名，如 A_C866bc6e5.dwg）。
  # 现在粘贴时会把根定义重命名成 CAD 里真正的块名
  # （如 衣柜_2026-12-02-15-54-21），名称不再含 dwg，所以再写一个定义属性
  # 作为稳定标记，避免所有识别点都依赖文件名。
  module CadSource
    ATTRIBUTE = 'cad_source'

    class << self
      # 标记某个定义是 CAD 线框来源。
      def mark(definition)
        return definition if definition.nil?

        definition.set_attribute('Sulinecad', ATTRIBUTE, true)
        definition
      end

      # 组件/组是否是 CAD 线框来源：名称含 dwg（旧数据）或带来源标记（新数据）。
      def source?(entity)
        return false unless entity.respond_to?(:definition)

        definition_source?(entity.definition)
      rescue StandardError
        false
      end

      # 定义本身是否是 CAD 线框来源（不依赖实例）。
      def definition_source?(definition)
        return false if definition.nil?
        return true if definition.name.to_s.match?(/dwg/i)

        definition.get_attribute('Sulinecad', ATTRIBUTE) == true
      rescue StandardError
        false
      end

      # 从定义树里找第一个能当柜类型的块名（去掉 SketchUp 的 #1 副本后缀）。
      # DWG 导入后最外层常是文件名包装块，真正的 CAD 块名在里面一层。
      # 返回 nil 表示没有可用的 CAD 块名。
      def cad_block_name(definition)
        queue = [definition]
        seen = {}
        until queue.empty?
          current = queue.shift
          next if current.nil? || seen[current.object_id]

          seen[current.object_id] = true
          name = current.name.to_s.strip
          return name.sub(/#\d+\z/, '') if CabinetType.from_name(name)

          current.entities.each do |child|
            # CAD 块在 DWG 导入后是 ComponentInstance；板件是 Group，
            # 不往下钻，避免把「前饰条」这类板件名当成柜类型。
            next unless child.is_a?(Sketchup::ComponentInstance)

            queue << child.definition
          end
        end
        nil
      rescue StandardError
        nil
      end
    end
  end
end
