# frozen_string_literal: true

# L2 参数学习测试：拟合算法、配置生效、样本反推、批量学习。
# 验证「从人工纠正样本学出通宽判断阈值」，让规则跨尺寸工作。

require 'tmpdir'

root = File.expand_path('..', __dir__) + '/'
%w[lib/threshold_learner.rb lib/feature_extractor.rb].each { |file| load root + file }

module ThresholdLearnerTest
  def self.run
    old_path = Sulinecad::ThresholdLearner.path
    temp_path = File.join(Dir.tmpdir, 'sulinecad_thresholds_test.json')
    File.delete(temp_path) if File.exist?(temp_path)
    Sulinecad::ThresholdLearner.path = temp_path
    results = []

    begin
      # 1) 没有配置时回退默认值
      assert(Sulinecad::ThresholdLearner.get('wide_ratio') == 0.8, '默认通宽阈值错误')
      assert(Sulinecad::ThresholdLearner.get('full_ratio') == 0.9, '默认局部阈值错误')
      results << 'PASS defaults'

      # 2) 拟合取两类中点
      samples = [
        { name: 'wide_ratio', value: 0.72, positive: false },
        { name: 'wide_ratio', value: 0.78, positive: false },
        { name: 'wide_ratio', value: 0.86, positive: true },
        { name: 'wide_ratio', value: 0.92, positive: true }
      ]
      value = Sulinecad::ThresholdLearner.fit(samples)
      assert((value - 0.82).abs < 1e-6, "拟合结果错误：#{value}")
      results << 'PASS fit'

      # 3) 两类不可分时不拟合（避免样本不足过拟合）
      inseparable = [
        { name: 'wide_ratio', value: 0.80, positive: true },
        { name: 'wide_ratio', value: 0.90, positive: false }
      ]
      assert(Sulinecad::ThresholdLearner.fit(inseparable).nil?, '不可分应返回 nil')
      results << 'PASS inseparable'

      # 4) 配置保存后生效，meta 一并保存
      Sulinecad::ThresholdLearner.save({ 'wide_ratio' => 0.85 },
                                       'sample_counts' => { 'wide_ratio' => 4 })
      assert(Sulinecad::ThresholdLearner.get('wide_ratio') == 0.85, '学习阈值未生效')
      assert(Sulinecad::ThresholdLearner.load['sample_counts']['wide_ratio'] == 4, '样本计数未保存')
      results << 'PASS config'

      # 5) 从案例特征 + 板件反推样本
      sample_case = {
        'features' => {
          'horizontal_lines' => [
            { 'x0' => 0.0, 'x1' => 700.0, 'y' => 100.0, 'ratio' => 1.0 },
            { 'x0' => 50.0, 'x1' => 300.0, 'y' => 200.0, 'ratio' => 0.36 }
          ]
        },
        'boards' => [
          { 'x0' => 0.0, 'x1' => 700.0, 'z0' => 100.0, 'z1' => 118.0 },
          { 'x0' => 50.0, 'x1' => 300.0, 'z0' => 400.0, 'z1' => 418.0 }
        ]
      }
      derived = Sulinecad::ThresholdLearner.samples_from_case(sample_case)
      assert(derived.length == 2, "样本数错误：#{derived.length}")
      assert(derived[0][:positive] && !derived[1][:positive], '样本正负标注错误')
      results << 'PASS samples'

      # 6) 批量学习：一正(1.0)一负(0.36) -> 阈值 0.68
      learned = Sulinecad::ThresholdLearner.learn([sample_case])
      assert((learned['wide_ratio'] - 0.68).abs < 1e-6, "批量学习结果错误：#{learned.inspect}")
      results << 'PASS learn'
    ensure
      Sulinecad::ThresholdLearner.path = old_path
      File.delete(temp_path) if File.exist?(temp_path)
    end

    results.join(' | ')
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_threshold_test_result = ThresholdLearnerTest.run
