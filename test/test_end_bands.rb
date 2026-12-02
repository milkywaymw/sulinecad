# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_end_bands.rb'; $su_end_bands_test_result
#
# 验证「上下端带等宽 → 底部做前饰条，不补底板」（饰柜 2026-12-02 纠正）：
#   350x1300 饰柜，左 50 / 右 18 边框，上下端带都是 50mm，中间 4 格。
#   对称时：底部 0..50 是前饰条，没有底板。
#   不对称时（底部 160 / 顶部 50）：仍按原规则补底板。
#
# 纯 Ruby 数据，不依赖模型里的样本，也不会改动用户柜体。

root = File.expand_path('..', __dir__) + '/'
%w[lib/settings.rb lib/debug_log.rb lib/board_semantics.rb lib/loop_finder.rb
   lib/board_relations.rb lib/case_template.rb lib/case_library.rb lib/cabinet_builder.rb]
  .each { |file| load root + file }

module SulinecadEndBandsTest
  MM = 25.4
  FACE_TOL = 0.025 / MM

  # 350x1300：外框 + 左右内线（50 / 332）+ 5 组双横线，上下端带都是 50mm。
  SYMMETRIC_MM = [
    [[0.0, 0.0], [350.0, 0.0]],
    [[350.0, 0.0], [350.0, 1300.0]],
    [[350.0, 1300.0], [0.0, 1300.0]],
    [[0.0, 1300.0], [0.0, 0.0]],
    [[50.0, 1300.0], [50.0, 0.0]],
    [[332.0, 0.0], [332.0, 1300.0]],
    [[50.0, 1250.0], [332.0, 1250.0]],
    [[50.0, 1232.0], [332.0, 1232.0]],
    [[50.0, 954.5], [332.0, 954.5]],
    [[50.0, 936.5], [332.0, 936.5]],
    [[50.0, 659.0], [332.0, 659.0]],
    [[50.0, 641.0], [332.0, 641.0]],
    [[50.0, 363.5], [332.0, 363.5]],
    [[50.0, 345.5], [332.0, 345.5]],
    [[50.0, 68.0], [332.0, 68.0]],
    [[50.0, 50.0], [332.0, 50.0]]
  ].freeze

  # 同一张图，但底部带改成 160mm（顶部仍是 50），用于确认不会误判。
  ASYMMETRIC_MM = (
    SYMMETRIC_MM.reject do |a, b|
      (a[1] == 50.0 && b[1] == 50.0) || (a[1] == 68.0 && b[1] == 68.0)
    end + [
      [[50.0, 160.0], [332.0, 160.0]],
      [[50.0, 178.0], [332.0, 178.0]]
    ]
  ).freeze

  def self.run
    check_symmetric_bands
    check_asymmetric_bands
    'PASS symmetric-end-bands | PASS asymmetric-keeps-bottom'
  end

  def self.check_symmetric_bands
    boards = build_with_rules(SYMMETRIC_MM)
    assert(boards.none? { |item| item['name'] == '底板' },
           '上下端带等宽时不应补底板')

    strips = boards.select { |item| item['name'] == '前饰条' }
    bottom = strips.find { |item| item['z0'] == 0.0 && item['z1'] == 50.0 }
    top = strips.find { |item| item['z0'] == 1250.0 && item['z1'] == 1300.0 }
    assert(!bottom.nil?, '缺少下前饰条')
    assert(bottom['z1'] == 50.0, "下前饰条高度错误：z#{bottom['z0']}..#{bottom['z1']}（预期 0..50）")
    assert(bottom['y0'] == 0.0 && bottom['y1'] == 18.0, '下前饰条应占前层')
    assert(!top.nil?, '缺少上前饰条')
    assert(top['z0'] == 1250.0, "上前饰条位置错误：z#{top['z0']}..#{top['z1']}（预期 1250..1300）")

    assert(boards.count { |item| item['material'] == '浅灰' } == 4,
           '规则层仍应给 4 格各出一扇门（无门由饰柜案例决定）')
  end

  def self.check_asymmetric_bands
    boards = build_with_rules(ASYMMETRIC_MM)
    assert(boards.any? { |item| item['name'] == '底板' },
           '底部带 160 / 顶部带 50 时仍应补底板')
    assert(boards.none? { |item| item['name'] == '前饰条' && item['z1'] == 160.0 },
           '不对称时不应生成下前饰条')
  end

  def self.build_with_rules(segments_mm)
    segments = segments_mm.map do |a, b|
      [[a[0] / MM, a[1] / MM], [b[0] / MM, b[1] / MM]]
    end
    faces = Sulinecad::LoopFinder.find_faces(segments, FACE_TOL)
    model = Sketchup.active_model
    instance = Sulinecad::CabinetBuilder.build(faces, settings, [0.0, 0.0, 0.0], segments)
    return [] if instance.nil?

    boards = Sulinecad::CaseLibrary.boards_from_entity(instance)
    definition = instance.definition
    instance.erase!
    model.definitions.remove(definition) if definition.instances.empty?
    boards
  end

  def self.settings
    { 'board_thickness_mm' => 18.0, 'depth_mm' => 402.0, 'name_prefix' => '柜体-',
      'thin_panel_material' => '浅灰', 'body_material' => 'default' }
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_end_bands_test_result = SulinecadEndBandsTest.run
