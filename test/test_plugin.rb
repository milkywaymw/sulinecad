# frozen_string_literal: true

# 在 SketchUp Ruby 控制台执行（把 <项目目录> 换成实际路径）：
#   load '<项目目录>/test/test_plugin.rb'
#   SulinecadTest.run
# 或在 MCP 中用 eval_ruby 执行同样语句。
# 注意：测试需要一个包含 CASES 所列源线框与理想柜体的本地 .skp 模型，
#       该模型含真实图纸，未包含在本仓库中。
# 测试场景：
#   1) A$Cc95078cb.DWG#1（1600×2400，板厚宽侧线）→ 组件#6 样式，15 块板
#   2) A$C881d055b.DWG（2000×2400，左 50 / 右 18）→ 组件#4 样式，20 块板（含横/竖见光板）
#   3) A$Cafb53e17.DWG（1600×2800，侧边线被 Y=2100 贯穿横线分段）→ 组件#5 样式，15 块板
#   4) A$C0933ab07.DWG（1600×850，只有左侧边线）→ 组件#7 样式，9 块板
#   5) A$C59f0e308.DWG（1600×850，两侧边线都止于顶横板下沿）→ 组件#8 样式，9 块板

module SulinecadTest
  ROOT = (File.expand_path('..', __dir__) + '/').freeze
  MM = 25.4
  TOL_MM = 1.0
  CASES = [
    ['A$Cc95078cb.DWG#1', '组件#6', 16],
    ['A$C881d055b.DWG', '组件#4', 20],
    ['A$Cafb53e17.DWG', '组件#5', 18],
    ['A$C0933ab07.DWG', '组件#7', 10],
    ['A$C59f0e308.DWG', '组件#8', 11],
    ['A$Cc4152fb8.DWG', '组件#20', 16],
    ['A$C1b20b5bd.DWG', '组件#21', 18],
    ['组件#23', '组件#24', 9],
    ['A$C3d82ebe0.DWG', '组件#30', 22],
    ['组件#32', '组件#31', 16],
    ['A$C075a03b7.DWG', '组件#33', 6],
    ['A$Cd3ca1070.DWG', '组件#34', 6],
    ['A$C3a49106c.DWG', '组件#35', 10],
    ['A$C1ccd8ec4.DWG', '组件#36', 9],
    ['A$C173243e3.DWG', '组件#37', 19],
    ['A_Ce4d160ed.dwg', '组件#41', 11],
    ['A$Cf15310a7.DWG', '组件#42', 6],
    # 书桌3：开放段占柜高 78%（592/760），不应补柜底底板（2026-12-02 纠正）。
    ['书桌3', '组#7', 7]
  ].freeze

  def self.run
    %w[lib/settings.rb lib/debug_log.rb lib/loop_finder.rb lib/cabinet_builder.rb
       ui/settings_dialog.rb sulinecad.rb].each { |file| load ROOT + file }

    model = Sketchup.active_model
    saved = model.selection.to_a
    results = []
    temp_ideals = []
    begin
      CASES.each do |source_name, ideal_name, expected|
        # 理想对象实例可能被清理，若定义仍在则临时放到远处供比较。
        exists = model.entities.any? do |e|
          e.respond_to?(:definition) && e.definition.name == ideal_name
        end
        unless exists
          definition = model.definitions.find { |d| d.name == ideal_name }
          if definition
            far_away = Geom::Transformation.translation(Geom::Vector3d.new(100_000, 0, 0))
            temp_ideals << model.active_entities.add_instance(definition, far_away)
          end
        end
        check_case(model, source_name, ideal_name, expected, results)
      end
    ensure
      cleanup(model)
      temp_ideals.each { |e| e.erase! rescue nil }
      model.selection.clear
      saved.each { |entity| model.selection.add(entity) rescue nil }
    end
    results.join(' | ')
  end

  def self.check_case(model, source_name, ideal_name, expected, results)
    source = model.entities.grep(Sketchup::ComponentInstance)
                  .find { |e| e.definition.name == source_name }
    ideal = model.entities.to_a.find { |e| e.respond_to?(:definition) && e.definition.name == ideal_name }
    raise "未找到测试线框 #{source_name}" unless source
    raise "未找到理想对象 #{ideal_name}" unless ideal

    cleanup(model)
    model.selection.clear
    model.selection.add(source)

    result = Sulinecad.generate
    raise "#{source_name} 生成失败：#{result[:message]}" if result[:instances].empty?
    instances = result[:instances]
    assert(instances.length == 1, "#{source_name} 柜体数量错误：#{instances.length}")
    instance = instances.first
    mine = instance.definition.entities.grep(Sketchup::Group).map { |e| signature(e) }.sort
    reference = ideal.definition.entities
                     .select { |e| e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance) }
                     .map { |e| signature(e) }.sort
    assert(mine.length == expected, "#{source_name} 板件数量错误：#{mine.length}（预期 #{expected}）")
    assert(mine == reference, "#{source_name} 与 #{ideal_name} 几何不一致")

    expected_material = Sulinecad::Settings.load['thin_panel_material'].to_s
    thin_panels = instance.definition.entities.grep(Sketchup::Group).select { |e| e.name == '格子薄板' }
    assert(thin_panels.all? { |e| (e.material ? e.material.name : '') == expected_material },
           "#{source_name} 格子薄板材质不一致（预期 #{expected_material}）")

    expected_body = Sulinecad::Settings.load['body_material'].to_s
    actual_body = instance.material ? instance.material.name : ''
    assert(actual_body == expected_body,
           "#{source_name} 柜体主体材质不一致（预期 #{expected_body}，实际 #{actual_body}）")

    origin = source.transformation.origin
    b = instance.bounds
    # 线框可能被居中（定义原点在几何中心），此时柜体左下角对齐的是线框包围盒最小值，
    # 而不是组件插入点；非居中线框两者相同，统一用包围盒即可覆盖两种输入。
    wire_min = source.bounds.min
    assert(near(b.min.x, wire_min.x) && near(b.min.y, wire_min.y), "#{source_name} 位置未跟随线框")
    assert(near(b.min.z, origin.z + 317.5 / MM), "#{source_name} 离地高度错误")

    results << "PASS #{source_name} -> #{ideal_name} (#{mine.length} boards)"
  end

  def self.signature(entity)
    b = entity.bounds
    [b.min.x, b.min.y, b.min.z, b.max.x, b.max.y, b.max.z].map { |v| (v * MM).round(2) }
  end

  def self.cleanup(model)
    model.entities.grep(Sketchup::ComponentInstance)
         .select { |instance| instance.name.start_with?('柜体-') }
         .each(&:erase!)
    model.definitions.select { |d| d.name.start_with?('柜体-') && d.instances.empty? }
         .each { |d| d.erase! rescue nil }
  end

  def self.near(actual, expected)
    (actual - expected).abs < TOL_MM
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end
