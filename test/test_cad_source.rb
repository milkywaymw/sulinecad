# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_cad_source.rb'; $su_cad_source_test_result
#
# 验证「粘贴后保留 CAD 块名」：
#   - 根定义是 DWG 文件名包装块（A_xxx.dwg）时，用嵌套块名重命名
#     （衣柜_2026-12-02-15-54-21），并打上 CAD 来源标记。
#   - 名称本身已是柜型时不改名，只补标记。
#   - 旧数据（定义名含 dwg、没有标记）仍被识别为 CAD 来源。
#   - 案例/报告的源名称优先用 CAD 块名，不再显示 A_xxx.dwg。
#
# 全部使用临时定义，不会碰用户模型里的对象。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/cabinet_type.rb lib/cad_source.rb
   lib/loop_finder.rb lib/cad_paste.rb lib/case_library.rb]
  .each { |file| load root + file }

module SulinecadCadSourceTest
  module_function

  def run
    model = Sketchup.active_model
    suffix = "#{Time.now.to_i}_#{rand(10_000)}"
    created_definitions = []
    created_instances = []

    begin
      # 1) 匿名文件名包装块 + 嵌套真实块名 → 改名成 CAD 块名。
      inner = model.definitions.add("衣柜_2026-12-02-15-54-21##{suffix}")
      created_definitions << inner
      add_edges(inner.entities, 2)

      wrapper = model.definitions.add("A_TEST#{suffix}.dwg")
      created_definitions << wrapper
      wrapper.entities.add_instance(inner, Geom::Transformation.new)

      top = model.entities.add_instance(wrapper, Geom::Transformation.new)
      created_instances << top

      renamed = Sulinecad::CadPaste.rename_to_cad_block(wrapper)
      assert(renamed.name.start_with?('衣柜_2026-12-02-15-54-21'),
             "根定义未改名为 CAD 块名：#{renamed.name}")
      assert(Sulinecad::CadSource.source?(top), '改名后应仍识别为 CAD 来源')
      assert(Sulinecad::CabinetType.from_entity(top) == '衣柜',
             "柜类型错误：#{Sulinecad::CabinetType.from_entity(top).inspect}")

      case_name = Sulinecad::CaseLibrary.send(:source_name, top)
      assert(case_name.start_with?('衣柜_2026-12-02-15-54-21'),
             "案例源名称错误：#{case_name}")

      # 2) 名称本身可读时保持原样，只补标记。
      named = model.definitions.add("书桌_2026-12-02-12-41-53##{suffix}")
      created_definitions << named
      add_edges(named.entities, 2)
      named_top = model.entities.add_instance(named, Geom::Transformation.new)
      created_instances << named_top
      before = named.name
      Sulinecad::CadPaste.rename_to_cad_block(named)
      assert(named.name == before, "可读名称不应被改名：#{named.name}")
      assert(Sulinecad::CadSource.source?(named_top), '可读名称也应带 CAD 来源标记')

      # 3) 旧数据：名称含 dwg、无标记，仍识别为 CAD 来源。
      legacy = model.definitions.add("A_LEGACY#{suffix}.dwg")
      created_definitions << legacy
      add_edges(legacy.entities, 1)
      legacy_top = model.entities.add_instance(legacy, Geom::Transformation.new)
      created_instances << legacy_top
      assert(Sulinecad::CadSource.source?(legacy_top), '旧 DWG 名称应识别为 CAD 来源')

      # 4) 普通柜体（Group 板件）不应被当成 CAD 来源。
      cabinet = model.definitions.add("组件##{suffix}")
      created_definitions << cabinet
      board = cabinet.entities.add_group
      board.name = '前饰条'
      board_top = model.entities.add_instance(cabinet, Geom::Transformation.new)
      created_instances << board_top
      assert(!Sulinecad::CadSource.source?(board_top), '普通柜体不应识别为 CAD 来源')
      assert(Sulinecad::CadSource.cad_block_name(cabinet).nil?,
             '普通柜体不应从板件名推断 CAD 块名')

      'PASS rename-to-cad-block | PASS keep-readable | PASS legacy-dwg | PASS cabinet-not-source'
    ensure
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

$su_cad_source_test_result = SulinecadCadSourceTest.run
