# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_cases.rb'; $su_case_test_result
#
# 验证案例库闭环：保存人工纠正 -> 线框签名命中 -> 按清单恢复 ->
# 停用后回退基础规则 -> 删除。使用临时案例库文件，不碰用户数据。

require 'tmpdir'

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb
   lib/case_library.rb sulinecad.rb].each { |file| load root + file }

module CaseLibTest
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
    temp_path = File.join(Dir.tmpdir, 'sulinecad_cases_test.json')
    File.delete(temp_path) if File.exist?(temp_path)
    Sulinecad::CaseLibrary.path = temp_path
    results = []

    begin
      source = model.entities.grep(Sketchup::ComponentInstance)
                    .find { |entity| entity.definition.name == 'A$Cf15310a7.DWG' }
      ideal = model.entities.to_a.find do |entity|
        entity.respond_to?(:definition) && entity.definition.name == '组件#42'
      end
      raise '缺少测试样本（源线框或人工纠正柜体）。' unless source && ideal

      reference = ideal.definition.entities.grep(Sketchup::Group)
                       .map { |group| signature(group) }.sort

      # 1) 保存案例
      record = Sulinecad::CaseLibrary.save(source, ideal, '回归测试')
      assert(record['boards'].length == reference.length,
             "保存板件数错误：#{record['boards'].length}")
      results << "PASS save (#{record['boards'].length} boards)"

      # 2) 线框签名命中
      segments = []
      Sulinecad::LoopFinder.collect_edges(source.definition.entities, nil, segments)
      hit = Sulinecad::CaseLibrary.find(segments)
      assert(!hit.nil?, '签名未命中已保存案例')
      results << 'PASS find'

      # 3) 直接按清单恢复，板件几何与人工纠正一致
      settings = Sulinecad::Settings.load
      instance = Sulinecad::CaseLibrary.build(hit, settings, source.transformation.origin.to_a)
      mine = instance.definition.entities.grep(Sketchup::Group)
                     .map { |group| signature(group) }.sort
      assert(mine == reference, '恢复的板件几何与人工纠正不一致')
      results << 'PASS build'
      instance.erase!

      # 4) 走 generate 主流程也应命中案例
      model.selection.clear
      model.selection.add(source)
      generated = Sulinecad.generate
      assert(generated[:instances].length == 1, 'generate 未生成柜体')
      gen = generated[:instances].first
      mine2 = gen.definition.entities.grep(Sketchup::Group)
                  .map { |group| signature(group) }.sort
      assert(mine2 == reference, 'generate 命中案例后板件几何不一致')
      results << 'PASS generate'
      gen.erase!

      # 5) 停用后不再命中，回退基础规则
      Sulinecad::CaseLibrary.set_enabled(record['id'], false)
      assert(Sulinecad::CaseLibrary.find(segments).nil?, '停用后仍然命中案例')
      results << 'PASS disable/fallback'

      # 6) 删除后列表清空
      Sulinecad::CaseLibrary.delete(record['id'])
      assert(Sulinecad::CaseLibrary.list.empty?, '删除后案例列表非空')
      results << 'PASS delete'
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

$su_case_test_result = CaseLibTest.run
