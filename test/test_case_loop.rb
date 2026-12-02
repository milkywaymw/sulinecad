# frozen_string_literal: true

# 验证「修改→保存→生成→再次编辑」闭环：
#   1) 板件未变时重新保存保留用户编辑的关系
#   2) 板件变化后重新保存重建默认关系（不恢复旧 fixed 尺寸）
#   3) 保存时的设置快照存在；设置变化后不再命中旧案例
#   4) 生成的柜体带稳定 case_id，编辑器可据此定位案例

require 'tmpdir'

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb
   lib/board_relations.rb lib/case_library.rb lib/pick_face_tool.rb
   ui/settings_dialog.rb ui/board_relations_dialog.rb sulinecad.rb].each { |file| load root + file }

module CaseLoopTest
  MM = 25.4

  def self.run
    model = Sketchup.active_model
    raise '请先打开模型。' if model.nil?

    saved_selection = model.selection.to_a
    old_path = Sulinecad::CaseLibrary.path
    temp_path = File.join(Dir.tmpdir, 'sulinecad_case_loop_test.json')
    File.delete(temp_path) if File.exist?(temp_path)
    Sulinecad::CaseLibrary.path = temp_path
    created_instances = []
    created_definitions = []
    results = []

    begin
      source = model.entities.grep(Sketchup::ComponentInstance)
                    .find { |entity| entity.definition.name == 'A$Cf15310a7.DWG' }
      ideal = model.entities.to_a.find do |entity|
        entity.respond_to?(:definition) && entity.definition.name == '组件#42'
      end
      raise '缺少测试样本。' unless source && ideal

      settings = Sulinecad::Settings.load
      record = Sulinecad::CaseLibrary.save(source, ideal, '闭环测试')

      # 1) 设置快照与关系保留
      assert(record['settings'].is_a?(Hash), '案例缺少设置快照')
      assert(record['settings']['board_thickness_mm'] == settings['board_thickness_mm'].to_f,
             '设置快照板厚不一致')
      edited = record['relations']['boards'].find { |rule| rule['name'] == '背板' }
      edited['faces']['x0'] = 'fixed(999)'
      Sulinecad::CaseLibrary.update_relations(record['id'], record['relations'])
      saved_again = Sulinecad::CaseLibrary.save(source, ideal, '闭环测试')
      kept = saved_again['relations']['boards'].find { |rule| rule['name'] == '背板' }
      assert(kept['faces']['x0'] == 'fixed(999)', '板件未变但用户编辑的关系丢失')
      results << 'PASS keep-relations'

      # 2) 板件变化后重新保存 -> 关系重建为新尺寸
      modified = model.definitions.add('TEMP_RESAVE')
      created_definitions << modified
      Sulinecad::CaseLibrary.boards_from_entity(ideal).each do |board|
        updated = board.dup
        updated['x0'] = board['x0'] + 10.0 if board['name'] == '背板'
        Sulinecad::CabinetBuilder.add_box(
          modified.entities,
          updated['x0'] / MM, updated['x1'] / MM,
          updated['y0'] / MM, updated['y1'] / MM,
          updated['z0'] / MM, updated['z1'] / MM,
          updated['name']
        )
      end
      modified_instance = model.active_entities.add_instance(modified, Geom::Transformation.new)
      created_instances << modified_instance
      rebuilt = Sulinecad::CaseLibrary.save(source, modified_instance, '闭环测试')
      rebuilt_back = rebuilt['relations']['boards'].find { |rule| rule['name'] == '背板' }
      expression = rebuilt_back['faces']['x0']
      # 板件几何变了：关系必须按新几何重建，且升级成断点表达式，不能恢复旧 fixed 尺寸。
      assert(expression != 'fixed(10.0)', "板件变化后仍恢复旧关系：#{expression}")
      assert(expression.match?(/\Aw[ xz]\d/), "板件变化后未重建为断点关系：#{expression}")
      results << 'PASS rebuild-relations'

      # 3) 设置变化后不再命中旧案例
      segments = []
      Sulinecad::LoopFinder.collect_edges(source.definition.entities, nil, segments)
      assert(!Sulinecad::CaseLibrary.find(segments, settings).nil?, '当前设置下未命中案例')
      changed = settings.merge('board_thickness_mm' => 30.0)
      assert(Sulinecad::CaseLibrary.find(segments, changed).nil?, '设置变化后仍命中旧案例')
      results << 'PASS settings-guard'

      # 4) 生成柜体带稳定 case_id
      instance = Sulinecad::CaseLibrary.build(rebuilt, settings, source.transformation.origin.to_a)
      created_instances << instance
      assert(instance.get_attribute('Sulinecad', 'case_id') == rebuilt['id'],
             '生成柜体缺少稳定 case_id')
      results << 'PASS stable-case-id'
    ensure
      created_instances.each { |entity| entity.erase! rescue nil }
      created_definitions.each { |definition| definition.erase! rescue nil }
      Sulinecad::CaseLibrary.path = old_path
      model.selection.clear
      saved_selection.each { |entity| model.selection.add(entity) rescue nil }
      File.delete(temp_path) if File.exist?(temp_path)
    end

    results.join(' | ')
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_case_loop_test_result = CaseLoopTest.run
