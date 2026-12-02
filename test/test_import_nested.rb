# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_import_nested.rb'; $su_import_nested_test_result
#
# 验证嵌套块的导入选择逻辑与「检查导入对象」报告：
#   - 必须选最外层根定义，不能误取某个内层块
#   - 递归边线数量要包含所有嵌套块
#   - 检查报告要能列出子树里的块名、图层与边线数
#
# 全部使用临时定义，不会碰用户模型里的对象。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cad_paste.rb lib/inspector.rb]
  .each { |file| load root + file }

module SulinecadImportNestedTest
  module_function

  def run
    model = Sketchup.active_model
    suffix = "#{Time.now.to_i}_#{rand(10_000)}"
    created_definitions = []
    created_instances = []

    begin
      inner = model.definitions.add("TEST_INNER_#{suffix}")
      created_definitions << inner
      add_edges(inner.entities, 3)

      outer = model.definitions.add("TEST_OUTER_#{suffix}")
      created_definitions << outer
      add_edges(outer.entities, 2)
      outer.entities.add_instance(inner, Geom::Transformation.new)

      wrapper = model.definitions.add("TEST_WRAPPER_#{suffix}")
      created_definitions << wrapper
      wrapper.entities.add_instance(outer, Geom::Transformation.new)

      top = model.entities.add_instance(wrapper, Geom::Transformation.new)
      created_instances << top

      chosen = Sulinecad::CadPaste.outermost_definition(created_definitions)
      assert(chosen.equal?(wrapper), "选错根定义：#{chosen && chosen.name}")

      edges = Sulinecad::CadPaste.recursive_edge_count(wrapper)
      assert(edges == 5, "递归边线数错误：#{edges}（预期 5）")

      model.selection.clear
      model.selection.add(top)
      report = Sulinecad::Inspector.build_report(model)
      assert(report['ok'], "检查报告失败：#{report['message']}")
      subtree = report['targets'].first['subtree']
      assert(subtree['block_names'].include?(outer.name), '报告缺少外层块名')
      assert(subtree['block_names'].include?(inner.name), '报告缺少内层块名')
      assert(subtree['edge_count'] == 5, "报告边线数错误：#{subtree['edge_count']}")
      assert(!subtree['layers'].empty?, '报告缺少图层')

      'PASS nested-root | PASS recursive-edges | PASS inspector-tree'
    ensure
      model.selection.clear
      created_instances.each { |entity| entity.erase! rescue nil }
      created_definitions.reverse_each do |definition|
        model.definitions.remove(definition) rescue nil
      end
    end
  end

  def add_edges(entities, count)
    count.times do |index|
      x = index.to_f
      entities.add_line([x, 0.0, 0.0], [x + 1.0, 0.0, 0.0])
    end
  end

  def assert(condition, message)
    raise message unless condition
  end
end

$su_import_nested_test_result = SulinecadImportNestedTest.run
