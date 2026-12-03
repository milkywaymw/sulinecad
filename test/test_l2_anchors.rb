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
