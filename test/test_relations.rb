# frozen_string_literal: true

# 在 MCP / Ruby 控制台执行：
#   load '<项目目录>/test/test_relations.rb'; $su_relations_test_result
#
# 验证：默认关系与原始清单一致；锚点绑定后参数变化驱动板件变化；
# 禁用板件生效；通过 generate 主流程验证关系已写入案例并生效。

require 'tmpdir'

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb
   lib/board_relations.rb lib/case_library.rb lib/pick_face_tool.rb
   ui/settings_dialog.rb ui/board_relations_dialog.rb sulinecad.rb].each { |file| load root + file }

module RelationsTest
  MM = 25.4

  def self.signature(entity)
    bounds = entity.bounds
    [bounds.min.x, bounds.min.y, bounds.min.z,
     bounds.max.x, bounds.max.y, bounds.max.z].map { |v| (v * MM).round(2) }
  end

  def self.run
    model = Sketchup.active_model
    raise '请先打开模型。' if model.nil?

    saved_selection = model.selection.to_a
    old_path = Sulinecad::CaseLibrary.path
    temp_path = File.join(Dir.tmpdir, 'sulinecad_relations_test.json')
    File.delete(temp_path) if File.exist?(temp_path)
    Sulinecad::CaseLibrary.path = temp_path
    results = []

    begin
      source = model.entities.grep(Sketchup::ComponentInstance)
                    .find { |entity| entity.definition.name == 'A$Cf15310a7.DWG' }
      ideal = model.entities.to_a.find do |entity|
        entity.respond_to?(:definition) && entity.definition.name == '组件#42'
      end
      raise '缺少测试样本。' unless source && ideal

      original = Sulinecad::CaseLibrary.boards_from_entity(ideal)
      origin = Sulinecad::CaseLibrary.boards_origin(original)
      normalized = original.map do |board|
        board.merge(
          'x0' => board['x0'] - origin[0], 'x1' => board['x1'] - origin[0],
          'y0' => board['y0'] - origin[1], 'y1' => board['y1'] - origin[1],
          'z0' => board['z0'] - origin[2], 'z1' => board['z1'] - origin[2]
        )
      end

      record = Sulinecad::CaseLibrary.save(source, ideal, '关系测试')
      relations = record['relations']
      assert(!relations.nil?, '保存案例时未生成默认关系')

      # 1) 默认关系（全 fixed）应用后与原始清单一致
      same = Sulinecad::BoardRelations.apply(normalized, relations)
      assert(same == normalized, '默认关系应用后与原始清单不一致')
      results << 'PASS default-relations'

      # 2) 把底板左右端绑定到侧板内面锚点，改柜宽后自动跟随
      bottom_rule = relations['boards'].find { |rule| rule['name'] == '底板' }
      assert(!bottom_rule.nil?, '找不到底板关系规则')
      bottom_rule['faces']['x0'] = 'left_inner'
      bottom_rule['faces']['x1'] = 'right_inner'
      relations['params']['width'] = 600.0
      applied = Sulinecad::BoardRelations.apply(normalized, relations)
      bottom = applied.find { |board| board['name'] == '底板' }
      assert(bottom['x0'] == 18.0, "底板左端未贴左侧板内面：#{bottom['x0']}")
      assert(bottom['x1'] == 582.0, "底板右端未贴右侧板内面：#{bottom['x1']}")
      results << 'PASS anchors/width'

      # 3) 板件面锚点：底板 x0 贴齐左侧板的 x1 面（点选生成的 b{i}_{face}）
      left_rule = relations['boards'].find { |rule| rule['name'] == '左侧板' }
      left_index = relations['boards'].index(left_rule)
      bottom_rule['faces']['x0'] = "b#{left_index}_x1"
      applied_left = Sulinecad::BoardRelations.apply(normalized, relations)
      bottom_left = applied_left.find { |board| board['name'] == '底板' }
      assert(bottom_left['x0'] == normalized[left_index]['x1'], '板件面锚点未生效')
      results << 'PASS board-face-anchor'
      bottom_rule['faces']['x0'] = 'left_inner'

      # 4) 禁用板件
      relations['boards'].find { |rule| rule['name'] == '左侧板' }['disabled'] = true
      applied2 = Sulinecad::BoardRelations.apply(normalized, relations)
      assert(applied2.none? { |board| board['name'] == '左侧板' }, '禁用板件仍然出现')
      results << 'PASS disable'

      # 5) 写入案例后走 generate 主流程验证
      Sulinecad::CaseLibrary.update_relations(record['id'], relations)
      model.selection.clear
      model.selection.add(source)
      generated = Sulinecad.generate
      assert(generated[:instances].length == 1, 'generate 未生成柜体')
      gen = generated[:instances].first
      boards = gen.definition.entities.grep(Sketchup::Group)
      assert(boards.length == 5, "禁用后板件数应为 5，实际 #{boards.length}")
      gen_bottom = boards.find { |group| group.name == '底板' }
      assert(!gen_bottom.nil?, '生成结果缺少底板')
      assert((gen_bottom.bounds.max.x * MM).round(2) == 582.0,
             "generate 中底板右端不是 582mm：#{(gen_bottom.bounds.max.x * MM).round(2)}")
      results << 'PASS generate/relations'
      gen.erase!

      # 6) 按板件几何反查案例（编辑器定位用）
      found = Sulinecad::CaseLibrary.find_case_by_boards(original)
      assert(!found.nil? && found['id'] == record['id'], '按板件几何未找到对应案例')
      results << 'PASS find-case-by-boards'
    ensure
      model.entities.grep(Sketchup::ComponentInstance)
           .select { |entity| entity.name.start_with?('柜体-') }
           .each { |entity| entity.erase! rescue nil }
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

$su_relations_test_result = RelationsTest.run
