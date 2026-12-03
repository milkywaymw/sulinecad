# frozen_string_literal: true

# 规则回归验证测试（纯数据，不需要模型）：
#   load '<项目目录>/test/test_rule_validator.rb'; $su_rule_validator_test_result
#
# 验证「改规则后逐板对比两份快照」：白名单来源可以变，其他来源变化即失败。

require 'json'
require 'tmpdir'

root = File.expand_path('..', __dir__) + '/'
load root + 'lib/rule_validator.rb'

module RuleValidatorTest
  def self.run
    results = []
    base = {
      'A.dwg' => [['前饰条', 'default', 0.0, 0.0, 0.0, 50.0, 18.0, 980.0]],
      'B.dwg' => [['底板', 'default', 0.0, 0.0, 0.0, 10.0, 10.0, 10.0]]
    }
    side_panel = ['见光板', 'default', 1512.5, 18.0, 18.0, 1530.5, 332.0, 2680.0]

    # 1) 只改了白名单来源 → 通过
    after = {
      'A.dwg' => base['A.dwg'] + [side_panel],
      'B.dwg' => base['B.dwg']
    }
    result = Sulinecad::RuleValidator.compare(base, after, allow: ['A.dwg'])
    assert(result.ok?, "白名单变化被误判为退化：#{result.unexpected.inspect}")
    assert(result.changed.length == 1 && result.allowed == ['A.dwg'], '变化来源统计错误')
    assert(result.changed.first['added'] == [side_panel], '新增板件未记录')
    results << 'PASS allowed'

    # 2) 非白名单来源变化 → 失败
    after = {
      'A.dwg' => base['A.dwg'] + [side_panel],
      'B.dwg' => [['底板', 'default', 0.0, 0.0, 0.0, 10.0, 10.0, 11.0]]
    }
    result = Sulinecad::RuleValidator.compare(base, after, allow: ['A.dwg'])
    assert(!result.ok?, '非白名单变化未被判失败')
    assert(result.unexpected == ['B.dwg'], "意外变化来源错误：#{result.unexpected.inspect}")
    assert(Sulinecad::RuleValidator.report(result).include?('FAIL'), '报告未标出失败')
    results << 'PASS unexpected'

    # 3) 快照顺序不同但内容一致 → 通过（比较与顺序无关）
    shuffled = { 'A.dwg' => base['A.dwg'], 'B.dwg' => base['B.dwg'] }
    assert(Sulinecad::RuleValidator.compare(base, shuffled).ok?, '顺序不同被误判为变化')
    results << 'PASS order-insensitive'

    # 4) 来源增删只是换了输入，提示但不判失败
    lost = { 'A.dwg' => base['A.dwg'] }
    result = Sulinecad::RuleValidator.compare(base, lost)
    assert(result.ok? && result.removed_sources == ['B.dwg'], '来源减少被误判为退化')
    assert(Sulinecad::RuleValidator.report(result).include?('WARN'), '来源变化未提示')
    extra = base.merge('C.dwg' => [side_panel])
    result = Sulinecad::RuleValidator.compare(base, extra)
    assert(result.added_sources == ['C.dwg'], '新增来源未提示')
    results << 'PASS sources'

    # 5) 快照文件读写
    temp = File.join(Dir.tmpdir, 'sulinecad_validator_test.json')
    File.write(temp, JSON.pretty_generate(base), encoding: 'UTF-8')
    loaded = Sulinecad::RuleValidator.load_dump(temp)
    assert(loaded.keys.sort == %w[A.dwg B.dwg], '快照读取失败')
    File.delete(temp) if File.exist?(temp)
    results << 'PASS dump'

    results.join(' | ')
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_rule_validator_test_result = RuleValidatorTest.run
