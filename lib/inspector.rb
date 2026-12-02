# frozen_string_literal: true

require 'json'
require 'time'
require 'fileutils'
require_relative 'settings'
require_relative 'debug_log'
require_relative 'loop_finder'
require_relative 'cad_source'

module Sulinecad
  # 检查导入对象：把选中对象（或顶层 DWG 导入对象）的实体树导出成 JSON，
  # 用于确认 DWG 导入后到底保留了哪些块名、图层和嵌套结构。
  #
  # 这是「块名 + 图层语义识别」的前置调查工具，不参与生成逻辑。
  module Inspector
    MM_PER_INCH = 25.4

    class << self
      # 供菜单调用：检查选择集，写文件并返回提示文字。
      def export(model = Sketchup.active_model)
        report = build_report(model)
        return report['message'] unless report['ok']

        path = write_file(JSON.pretty_generate(report))
        DebugLog.log("Inspector: exported #{path} targets=#{report['targets'].length}")
        "已导出导入对象检查报告：\n#{path}"
      rescue StandardError => e
        DebugLog.log("Inspector FAILED: #{e.message}")
        "检查导入对象失败：#{e.message}"
      end

      # 纯数据构建，便于测试（不写文件、不依赖 UI）。
      def build_report(model = Sketchup.active_model)
        return { 'ok' => false, 'message' => '请先打开一个 SketchUp 模型。' } if model.nil?

        targets = model.selection.to_a
        targets = default_targets(model) if targets.empty?
        if targets.empty?
          return { 'ok' => false,
                   'message' => '请先选中要检查的对象（线框或块），或导入一个 DWG。' }
        end

        {
          'ok' => true,
          'exported_at' => Time.now.iso8601,
          'version' => (defined?(Sulinecad::VERSION) ? Sulinecad::VERSION : nil),
          'selection_count' => model.selection.length,
          'targets' => targets.map { |entity| describe(entity) }
        }
      end

      # 无选择时默认检查顶层 CAD 线框对象。
      def default_targets(model)
        model.entities.to_a.select do |entity|
          container?(entity) && CadSource.source?(entity)
        end
      end

      # 单个对象的描述：类型、块名、图层、包围盒；容器再递归展开子对象。
      def describe(entity)
        info = {
          'type' => type_name(entity),
          'entity_id' => (entity.respond_to?(:entityID) ? entity.entityID : nil),
          'instance_name' => (entity.respond_to?(:name) ? entity.name.to_s : ''),
          'layer' => entity_layer(entity),
          'bounds_mm' => bounds_mm(entity)
        }
        return info unless container?(entity)

        definition = entity.definition
        info['definition_name'] = definition.name.to_s
        info['definition_entity_id'] = definition.entityID
        info['direct_edges'] = definition.entities.grep(Sketchup::Edge).length
        info['recursive_edges'] = LoopFinder.collect_edges(definition.entities).length
        # 只展开子块，不逐条列出边线，否则大图会有几千条记录。
        info['children'] = definition.entities.select { |child| container?(child) }
                                             .map { |child| describe(child) }
        info['subtree'] = subtree_summary(entity)
        info
      end

      # 子树里出现过的块名、图层与边线总数，直接回答「哪些语义信息进来了」。
      def subtree_summary(entity)
        names = []
        layers = []
        walk(entity) do |item|
          layers << entity_layer(item)
          names << item.definition.name.to_s if container?(item)
        end
        definition = container?(entity) ? entity.definition : nil
        {
          'block_names' => names.reject(&:empty?).uniq,
          'layers' => layers.reject(&:empty?).uniq,
          'edge_count' => definition ? LoopFinder.collect_edges(definition.entities).length : 0
        }
      end

      def write_file(json)
        dir = Settings.cache_dir
        FileUtils.mkdir_p(dir)
        path = File.join(dir, "sulinecad_inspect_#{Time.now.strftime('%Y%m%d_%H%M%S')}.json")
        File.write(path, json, encoding: 'UTF-8')
        prune_files(File.join(dir, 'sulinecad_inspect_*.json'), 20)
        path
      rescue StandardError => e
        DebugLog.log("Inspector write failed: #{e.message}")
        File.join(Settings.cache_dir, 'sulinecad_inspect_fallback.json')
      end

      private

      def container?(entity)
        entity.is_a?(Sketchup::ComponentInstance) || entity.is_a?(Sketchup::Group)
      end

      def walk(entity, seen = {}, &block)
        return if entity.nil? || seen[entity.object_id]

        seen[entity.object_id] = true
        yield entity
        return unless container?(entity)

        entity.definition.entities.each { |child| walk(child, seen, &block) }
      end

      def type_name(entity)
        entity.class.name.split('::').last
      end

      def entity_layer(entity)
        entity.respond_to?(:layer) && entity.layer ? entity.layer.name.to_s : ''
      rescue StandardError
        ''
      end

      def bounds_mm(entity)
        bounds = entity.bounds
        return nil if bounds.nil?

        {
          'min' => point_mm(bounds.min),
          'max' => point_mm(bounds.max),
          'size' => point_mm(bounds.width, bounds.height, bounds.depth)
        }
      rescue StandardError
        nil
      end

      def point_mm(*values)
        values.flatten.first(3).map { |value| (value.to_f * MM_PER_INCH).round(2) }
      end

      def prune_files(pattern, keep)
        files = Dir.glob(pattern).select { |path| File.file?(path) }
        return if files.length <= keep

        files.sort_by { |path| File.mtime(path) }.first(files.length - keep).each do |path|
          File.delete(path) rescue nil
        end
      rescue StandardError => e
        DebugLog.log("Inspector prune failed: #{e.message}")
      end
    end
  end
end
