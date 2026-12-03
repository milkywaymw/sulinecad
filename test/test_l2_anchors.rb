# frozen_string_literal: true

# L2 锚点归纳测试（纯数据，不需要模型）：
#   load '<项目目录>/test/test_l2_anchors.rb'; $su_l2_anchors_test_result
#
# 验证「同一处修正在不同尺寸柜体上重复出现时，字段被归纳成锚点表达式」，
# 以及归纳不出跨尺寸关系时退回 fixed(...) 并标记需人工复核。

require 'json'
require 'tmpdir'

root = File.expand_path('..', __dir__) + '/'
load root + 'lib/l2_trainer.rb'

module L2AnchorsTest
  def self.run
    old_path = Sulinecad::L2Trainer.path
    temp = File.join(Dir.tmpdir, 'sulinecad_l2_anchors_test.json')
    File.delete(temp) if File.exist?(temp)
    Sulinecad::L2Trainer.path = temp
    results = []

    begin
      # 两个不同高度的柜体，右侧板都被人工拉到柜顶：应归纳成 top。
      write_samples(temp, [
        sample(2800.0, 2750.0, 2800.0),
        sample(2400.0, 2350.0, 2400.0)
      ])
      learning = Sulinecad::L2Trainer.learn
      rule = learning['rules'].first
      assert(rule['anchored']['z1'] == 'top', "z1 未归纳成 top：#{rule['anchored'].inspect}")
      where = rule['board_where']
      assert(where.any? { |item| item['field'] == 'y1' && item['value'] == 'back' },
             "y1 未定位到背板：#{where.inspect}")
      assert(where.any? { |item| item['field'] == 'z0' && item['value'] == 'floor' },
             "z0 未定位到柜底：#{where.inspect}")
      assert(where.none? { |item| item['field'] == 'z1' },
             '被修改的面不应出现在选择器里')
      results << 'PASS anchored'

      proposals = Sulinecad::RuleEngine.propose_from_learning(learning)
      candidate = proposals['rules'].first
      assert(candidate['fields']['z1'] == 'top', "候选未使用锚点：#{candidate['fields'].inspect}")
      assert(candidate['board']['where'].length >= 3, '候选缺少板件级选择器')
      assert(candidate['note'].include?('回归验证'), "候选说明未提示验证：#{candidate['note']}")
      results << 'PASS proposal-anchors'

      # 两个不同高度的柜体都改成同一个绝对高度：无法归纳成锚点，退回 fixed。
      write_samples(temp, [
        sample(2800.0, 2750.0, 1234.5),
        sample(2400.0, 2350.0, 1234.5)
      ])
      fallback = Sulinecad::L2Trainer.learn['rules'].first
      assert(fallback['anchored'].nil? || fallback['anchored'].empty?,
             "不该归纳出锚点：#{fallback['anchored'].inspect}")
      fallback_candidate = Sulinecad::RuleEngine.propose_from_learning(
        { 'rules' => [fallback] }
      )['rules'].first
      expected = format('fixed(%.4f)', 1234.5 / 25.4)
      assert(fallback_candidate['fields']['z1'] == expected,
             "未退回固定值：#{fallback_candidate['fields'].inspect}")
      assert(fallback_candidate['note'].include?('人工'), '固定值候选未提示人工复核')
      results << 'PASS fixed-fallback'

      # 条件归纳：全库恒定的特征不进规则条件，只有会变化的才保留
      neg = sample(2200.0, 2150.0, 2200.0)
      neg['conditions'] = { 'wide_top' => false, 'wide_ratio' => 0.8 }
      neg['changes'] = [{
        'action' => 'changed', 'name' => '底板',
        'fields' => { 'x0' => [0.0, 18.0] },
        'geometry' => { 'x0' => 0.0, 'x1' => 18.0, 'y0' => 18.0,
                        'y1' => 332.0, 'z0' => 0.0, 'z1' => 18.0 },
        'source' => 'x'
      }]
      pos1 = sample(2800.0, 2750.0, 2800.0)
      pos1['conditions'] = { 'wide_top' => true, 'wide_ratio' => 0.8 }
      pos2 = sample(2400.0, 2350.0, 2400.0)
      pos2['conditions'] = { 'wide_top' => true, 'wide_ratio' => 0.8 }
      write_samples(temp, [pos1, pos2, neg])
      learned = Sulinecad::L2Trainer.learn['rules']
      side_rule = learned.find { |rule| rule['pattern'].include?('右侧板') }
      assert(side_rule['conditions'].key?('wide_top'), '有区分度的条件被误删')
      assert(!side_rule['conditions'].key?('wide_ratio'), '全库恒定的条件未被丢弃')
      results << 'PASS conditions'

      # 增板 / 删板：extra 变成删板候选，missing 变成补板候选
      extra_sample = sample(2000.0, 1000.0, 1000.0)
      extra_sample['changes'] = [{
        'action' => 'extra', 'name' => '门板', 'fields' => {},
        'geometry' => { 'x0' => 100.0, 'x1' => 118.0, 'y0' => 0.0,
                        'y1' => 18.0, 'z0' => 0.0, 'z1' => 1000.0 },
        'source' => 'x'
      }]
      missing_sample = sample(2000.0, 1000.0, 1000.0)
      missing_sample['changes'] = [{
        'action' => 'missing', 'name' => '见光板', 'fields' => {},
        'geometry' => { 'x0' => 1512.5, 'x1' => 1530.5, 'y0' => 18.0,
                        'y1' => 332.0, 'z0' => 18.0, 'z1' => 2680.0 },
        'source' => 'x'
      }]
      write_samples(temp, [extra_sample, missing_sample, neg])
      actions = Sulinecad::L2Trainer.learn['rules']
      remove_candidate = actions.find { |rule| rule['pattern'].start_with?('extra:') }
      add_candidate = actions.find { |rule| rule['pattern'].start_with?('missing:') }
      assert(remove_candidate && !remove_candidate['board_where'].empty?, '删板候选缺少定位条件')
      assert(add_candidate && add_candidate['board_anchored'].key?('y1'), '补板候选缺少锚点几何')
      results << 'PASS board-actions'

      # 样本自带快照：源线框 + 生成/纠正板件 + 关键设置，便于离线复算和回归
      write_samples(temp, [])
      report = {
        'version' => 'test',
        'source' => { 'name' => 'snap.dwg', 'signature' => 'snap-sig' },
        'settings' => {
          'depth_mm' => 350.0, 'board_thickness_mm' => 18.0,
          'thin_panel_material' => '浅灰', 'body_material' => 'default',
          'use_cases' => true, 'tolerance_mm' => 0.025, 'unrelated' => 1
        },
        'wireframe' => {
          'segments_mm' => [[[0.0, 0.0], [1000.0, 0.0]]],
          'faces_mm' => [[[0.0, 0.0], [1000.0, 0.0], [1000.0, 2000.0], [0.0, 2000.0]]]
        },
        'cabinets' => {
          'generated' => { 'boards' => [board_hash] },
          'corrected' => { 'boards' => [board_hash] }
        },
        'diff' => []
      }
      imported = Sulinecad::L2Trainer.import(report, {})
      snapshot = imported['snapshot']
      assert(snapshot && snapshot['wireframe']['segments_mm'].length == 1, '快照未保存源线框')
      assert(snapshot['boards']['generated'].first['name'] == '右侧板', '快照未保存生成板件')
      assert(snapshot['boards']['corrected'].first['z1'] == 2000.0, '快照未保存纠正板件')
      assert(snapshot['settings'].keys.sort == %w[board_thickness_mm body_material depth_mm
                                                  thin_panel_material tolerance_mm use_cases].sort,
             "设置快照错误：#{snapshot['settings'].keys.inspect}")
      results << 'PASS snapshot'

      results.join(' | ')
    ensure
      Sulinecad::L2Trainer.path = old_path
      File.delete(temp) if File.exist?(temp)
    end
  end

  def self.write_samples(path, samples)
    File.write(path, JSON.pretty_generate({ 'schema' => 1, 'samples' => samples }),
               encoding: 'UTF-8')
  end

  def self.board_hash
    { 'name' => '右侧板', 'material' => 'default',
      'x0' => 982.0, 'y0' => 0.0, 'z0' => 0.0,
      'x1' => 1000.0, 'y1' => 350.0, 'z1' => 2000.0 }
  end

  def self.sample(height, before_z1, after_z1)
    {
      'id' => height.to_i,
      'source_name' => "test_#{height.to_i}.dwg",
      'signature' => "sig_#{height.to_i}",
      'conditions' => { 'outer_height_mm' => height },
      'metrics' => {
        'width_mm' => 1200.0, 'depth_mm' => 350.0,
        'height_mm' => height, 'thickness_mm' => 18.0
      },
      'changes' => [{
        'action' => 'changed',
        'name' => '右侧板',
        'fields' => { 'z1' => [before_z1, after_z1] },
        'geometry' => { 'x0' => 0.0, 'x1' => 18.0, 'y0' => 0.0, 'y1' => 350.0,
                        'z0' => 0.0, 'z1' => before_z1 },
        'source' => 'cabinet_builder.rb:461'
      }]
    }
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_l2_anchors_test_result = L2AnchorsTest.run
