# frozen_string_literal: true

# 在 SketchUp Ruby 控制台执行：
#   load '<项目目录>/test/test_asymmetric_side.rb'
#   SulinecadAsymmetricSideTest.run

module SulinecadAsymmetricSideTest
  ROOT = (File.expand_path('..', __dir__) + '/').freeze
  SOURCE = '书桌_2026-12-02-12-41-19'

  def self.run
    %w[lib/settings.rb lib/loop_finder.rb lib/cabinet_builder.rb].each do |file|
      load ROOT + file
    end

    model = Sketchup.active_model
    source = model.definitions.find { |definition| definition.name == SOURCE }
    raise "未找到测试线框 #{SOURCE}" unless source

    settings = Sulinecad::Settings.load
    tolerance = settings['tolerance_mm'].to_f / 25.4
    segments = Sulinecad::LoopFinder.collect_edges(source.entities)
    faces = Sulinecad::LoopFinder.find_faces(segments, tolerance)
    instance = Sulinecad::CabinetBuilder.build(faces, settings, [0, 0, 0], segments)
    raise '生成失败' unless instance

    begin
      boards = instance.definition.entities.grep(Sketchup::Group)
      raise "板件数错误：#{boards.length}（预期 8）" unless boards.length == 8

      right = boards.find { |board| board.name == '右侧板' }
      raise '未找到右侧板' unless right

      bounds = right.bounds
      actual = [bounds.min.y, bounds.max.z].map { |value| (value * 25.4).round(1) }
      raise "右侧板应缩进前饰条并通到顶横板下沿，实际 #{actual.inspect}" unless actual == [18.0, 742.0]
    ensure
      definition_name = instance.definition.name
      instance.erase! rescue nil
      definition = model.definitions.find { |item| item.name == definition_name }
      definition.erase! if definition && definition.instances.empty? rescue nil
    end

    'PASS asymmetric_side (short side extended and inset)'
  end
end
