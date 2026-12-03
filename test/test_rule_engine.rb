# frozen_string_literal: true

# 在 SketchUp Ruby 控制台 / MCP 执行：
#   load '<项目目录>/test/test_rule_engine.rb'; $su_rule_engine_test_result
#
# 纯数据测试（不需要模型）：规则表加载、条件求值、set / add_board 两类规则。

require 'json'
require 'tmpdir'

root = File.expand_path('..', __dir__) + '/'
%w[lib/rule_engine.rb].each { |file| load root + file }

module RuleEngineTest
  ROOT = File.expand_path('..', __dir__) + '/'

  def self.run
    old_path = Sulinecad::RuleEngine.path
    temp = File.join(Dir.tmpdir, 'sulinecad_rules_test.json')
    File.delete(temp) if File.exist?(temp)
    Sulinecad::RuleEngine.path = temp
    results = []

    begin
      # 1) 没有规则表时返回默认值
      assert(Sulinecad::RuleEngine.value('x', {}, {}, default: 9.0) == 9.0, '空规则表未回退默认值')
      assert(Sulinecad::RuleEngine.boards({}, {}).empty?, '空规则表不应产出板件')
      results << 'PASS empty'

      rules = {
        'schema' => 1,
        'rules' => [
          {
            'id' => 'pick_back', 'type' => 'set', 'enabled' => true,
            'when' => { 'all' => [
              { 'f' => 'left_empty', 'op' => 'eq', 'v' => true },
              { 'f' => 'right_empty', 'op' => 'eq', 'v' => false }
            ] },
            'set' => { 'value' => 'outer_x0' }
          },
          {
            'id' => 'disabled', 'type' => 'set', 'enabled' => false,
            'when' => nil, 'set' => { 'value' => 't' }
          },
          {
            'id' => 'bottom_trim', 'type' => 'add_board', 'enabled' => true,
            'when' => { 'any' => [
              { 'f' => 'symmetric', 'op' => 'eq', 'v' => true },
              { 'f' => 'force', 'op' => 'truthy' }
            ] },
            'board' => {
              'name' => '前饰条', 'x0' => 'left_edge', 'x1' => 'right_edge',
              'y0' => 'front', 'y1' => 't', 'z0' => 'front', 'z1' => 'band_top'
            }
          }
        ]
      }
      File.write(temp, JSON.pretty_generate(rules), encoding: 'UTF-8')
      anchors = {
        't' => 0.7, 'front' => 0.0, 'outer_x0' => 1.0,
        'left_edge' => 2.0, 'right_edge' => 8.0, 'band_top' => 3.0
      }

      # 2) 条件不满足 / 规则停用 → 默认值
      assert(Sulinecad::RuleEngine.value('pick_back', { 'left_empty' => false }, anchors,
                                         default: 5.0) == 5.0, '条件不满足未回退')
      assert(Sulinecad::RuleEngine.value('disabled', {}, anchors, default: 5.0) == 5.0,
             '停用规则不应生效')
      results << 'PASS fallback'

      # 3) set 规则从锚点取值
      features = { 'left_empty' => true, 'right_empty' => false }
      assert((Sulinecad::RuleEngine.value('pick_back', features, anchors, default: 5.0) - 1.0).abs < 0.001,
             'set 规则未返回锚点值')
      results << 'PASS set'

      # 4) add_board 规则输出求值后的板件
      boards = Sulinecad::RuleEngine.boards({ 'symmetric' => true }, anchors, ids: ['bottom_trim'])
      assert(boards.length == 1, "add_board 板数错误：#{boards.length}")
      board = boards.first
      assert(board['name'] == '前饰条' && (board['x0'] - 2.0).abs < 0.001 &&
             (board['x1'] - 8.0).abs < 0.001 && (board['z1'] - 3.0).abs < 0.001,
             "板件几何错误：#{board.inspect}")
      assert(Sulinecad::RuleEngine.boards({ 'symmetric' => false, 'force' => true }, anchors).length == 1,
             'any / truthy 条件失败')
      assert(Sulinecad::RuleEngine.boards({ 'symmetric' => false }, anchors,
                                          ids: ['bottom_trim']).empty?, '条件不满足仍产板')
      results << 'PASS add_board'

      # 5) all / any / not / 数值比较
      assert(Sulinecad::RuleEngine.match?({ 'not' => { 'f' => 'x', 'op' => 'eq', 'v' => 1 } },
                                         { 'x' => 2 }), 'not 失败')
      assert(Sulinecad::RuleEngine.match?({ 'f' => 'h', 'op' => 'gte', 'v' => 18 }, { 'h' => 18 }),
             'gte 失败')
      assert(!Sulinecad::RuleEngine.match?({ 'f' => 'h', 'op' => 'lt', 'v' => 18 }, { 'h' => 18 }),
             'lt 失败')
      results << 'PASS conditions'

      # 6) 仓库里的真实规则表能加载
      Sulinecad::RuleEngine.path = File.join(ROOT, 'sulinecad_rules.json')
      real = Sulinecad::RuleEngine.rules
      assert(real.length >= 2, '真实规则表条数不足')
      assert(real.any? { |rule| rule['id'] == 'back_panel_inset' }, '缺少背板内缩规则')
      assert(real.any? { |rule| rule['id'] == 'bottom_band_trim' }, '缺少底部前饰条规则')
      real_anchors = { 't' => 0.7, 'front' => 0.0, 'outer_x0' => 3.5, 'left_edge' => 2.0,
                       'right_edge' => 8.0, 'band_x0' => 2.0, 'band_x1' => 8.0,
                       'bottom_band_top' => 4.0 }
      hit = Sulinecad::RuleEngine.value(
        'back_panel_inset',
        { 'left_strips_empty' => true, 'right_strips_empty' => false,
          'has_internal_dividers' => false },
        real_anchors, default: 99.0
      )
      assert((hit - 3.5).abs < 0.001, "真实背板规则未生效：#{hit}")
      real_boards = Sulinecad::RuleEngine.boards({ 'symmetric_end_bands' => true }, real_anchors)
      assert(real_boards.length == 1 && real_boards.first['name'] == '前饰条',
             "真实底部规则未生效：#{real_boards.inspect}")
      top_anchors = { 't' => 18.0, 'left_edge' => 50.0, 'right_edge' => 1500.0,
                      'top_x0' => 50.0, 'top_x1' => 1482.0 }
      top_ids = %w[top_board_x0_split top_board_x0_inset top_board_x0_wide]
      split = { 'wide_left' => true, 'split_sides' => true, 'inset_left' => true }
      inset = { 'wide_left' => true, 'split_sides' => false, 'inset_left' => true }
      narrow = { 'wide_left' => false, 'split_sides' => false, 'inset_left' => false }
      assert(Sulinecad::RuleEngine.choose(top_ids, split, top_anchors, default: 99.0) == 32.0,
             '宽边框分段时顶横板起点错误')
      assert(Sulinecad::RuleEngine.choose(top_ids, inset, top_anchors, default: 99.0) == 50.0,
             '宽边框通顶时顶横板起点错误')
      assert(Sulinecad::RuleEngine.choose(top_ids, narrow, top_anchors, default: 99.0) == 99.0,
             '非宽边框未回退默认值')
      results << 'PASS shipped-rules'

      # 7) set_field：启用时按板名改写坐标，未启用 / 无上下文时不改
      Sulinecad::RuleEngine.path = temp
      File.write(temp, JSON.pretty_generate({
        'schema' => 1,
        'rules' => [{
          'id' => 'fix_back_y', 'type' => 'set_field', 'enabled' => true,
          'when' => { 'all' => [{ 'f' => 'symmetric', 'op' => 'eq', 'v' => true }] },
          'board' => { 'name' => '背板' },
          'fields' => { 'y1' => 'fixed(0.5)' }
        }]
      }), encoding: 'UTF-8')
      context = { 'features' => { 'symmetric' => true }, 'anchors' => { 't' => 0.7 } }
      coords = [1.0, 2.0, 3.0, 4.0, 5.0, 6.0]
      changed = Sulinecad::RuleEngine.apply_fields('背板', coords, context)
      assert((changed[3] - 0.5).abs < 0.001, "set_field 未改写 y1：#{changed.inspect}")
      assert(Sulinecad::RuleEngine.apply_fields('背板', coords, nil) == coords, '无上下文仍改写')
      assert(Sulinecad::RuleEngine.apply_fields('侧板', coords, context) == coords, '板名不符仍改写')
      results << 'PASS set_field'

      # 7b) 板件级选择：一个柜里多块同名板，只改选择器命中的那一块
      File.write(temp, JSON.pretty_generate({
        'schema' => 1,
        'rules' => [
          {
            'id' => 'only_top', 'type' => 'set_field', 'enabled' => true, 'when' => nil,
            'board' => { 'name' => '横向板',
                         'where' => [{ 'field' => 'z0', 'op' => 'eq', 'value' => 'top' }] },
            'fields' => { 'z1' => 'top' }
          },
          {
            'id' => 'second_panel', 'type' => 'set_field', 'enabled' => true, 'when' => nil,
            'board' => { 'name' => '竖向板', 'nth' => 2 },
            'fields' => { 'x0' => 'fixed(1.0)' }
          },
          {
            'id' => 'no_selector', 'type' => 'set_field', 'enabled' => true, 'when' => nil,
            'board' => {}, 'fields' => { 'y0' => 'fixed(9.0)' }
          }
        ]
      }), encoding: 'UTF-8')
      scoped = { 'features' => {}, 'anchors' => { 't' => 0.7, 'top' => 4.0 } }
      lower = [0.0, 2.0, 0.0, 1.0, 0.0, 1.0]
      upper = [0.0, 2.0, 0.0, 1.0, 4.0, 4.0]
      assert(Sulinecad::RuleEngine.apply_fields('横向板', lower, scoped) == lower,
             'where 不匹配的板不应改写')
      assert((Sulinecad::RuleEngine.apply_fields('横向板', upper, scoped)[5] - 4.0).abs < 0.001,
             'where 命中的板未改写')
      first_panel = Sulinecad::RuleEngine.apply_fields('竖向板', lower, scoped)
      second_panel = Sulinecad::RuleEngine.apply_fields('竖向板', lower, scoped)
      assert(first_panel == lower, 'nth=2 不应改第 1 块同名板')
      assert((second_panel[0] - 1.0).abs < 0.001, 'nth=2 未改第 2 块同名板')
      assert(Sulinecad::RuleEngine.apply_fields('任意板', lower, scoped) == lower,
             '空选择器不应匹配任何板')
      results << 'PASS board-scope'

      # 7c) remove_board：命中时不生成这块板，同样用选择器定位
      File.write(temp, JSON.pretty_generate({
        'schema' => 1,
        'rules' => [{
          'id' => 'rm_open_shelf', 'type' => 'remove_board', 'enabled' => true, 'when' => nil,
          'board' => { 'name' => '见光板',
                       'where' => [{ 'field' => 'z0', 'op' => 'eq', 'value' => 'top' }] }
        }]
      }), encoding: 'UTF-8')
      rm_context = { 'features' => {}, 'anchors' => { 't' => 0.7, 'top' => 4.0 } }
      assert(Sulinecad::RuleEngine.remove_board?('见光板', upper, rm_context),
             'remove_board 未命中')
      assert(!Sulinecad::RuleEngine.remove_board?('见光板', lower, rm_context),
             'remove_board 误删其他位置的板')
      assert(!Sulinecad::RuleEngine.remove_board?('侧板', upper, rm_context),
             'remove_board 误删同名之外的板')
      assert(!Sulinecad::RuleEngine.remove_board?('见光板', upper, nil),
             '无上下文时不应删板')
      results << 'PASS remove-board'

      # 8) L2 学习结果 → 候选行（默认停用）
      learning = { 'rules' => [{
        'pattern' => 'changed:(空名):z0,z1', 'count' => 3, 'confidence' => 'medium',
        'conditions' => { 'wide_left' => true, 'outer_width_mm' => 2000 },
        'field_changes' => { 'z0' => [600.0, 618.0], 'z1' => [2100.0, 2118.0] },
        'sources' => ['cabinet_builder.rb:629']
      }] }
      proposals = Sulinecad::RuleEngine.propose_from_learning(learning)
      assert(proposals['rules'].length == 1, '未生成候选')
      candidate = proposals['rules'].first
      assert(candidate['enabled'] == false && candidate['type'] == 'set_field', '候选不应默认启用')
      assert(candidate['board']['name'] == '', '(空名) 未转换')
      assert(candidate['fields']['z0'] == format('fixed(%.4f)', 618.0 / 25.4),
             "字段值未转英寸：#{candidate['fields'].inspect}")
      assert(candidate['when']['all'].length == 2, '条件未转换')
      proposal_path = Sulinecad::RuleEngine.write_proposals(proposals, Dir.tmpdir)
      assert(File.exist?(proposal_path), '候选文件未写入')
      File.delete(proposal_path) if File.exist?(proposal_path)
      results << 'PASS proposals'

      # 8b) 增板 / 删板候选 + 稳定 ID
      remove_learning = { 'rules' => [{
        'pattern' => 'extra:(空名):-', 'count' => 3, 'confidence' => 'medium',
        'conditions' => { 'wide_top' => true },
        'field_changes' => {},
        'board_where' => [{ 'field' => 'z0', 'op' => 'eq', 'value' => 'top' }],
        'sources' => ['cabinet_builder.rb:876']
      }] }
      remove_rule = Sulinecad::RuleEngine.propose_from_learning(remove_learning)['rules'].first
      assert(remove_rule && remove_rule['type'] == 'remove_board', '多出来的板未生成删板候选')
      assert(remove_rule['board']['where'].length == 1, '删板候选缺少定位')
      assert(remove_rule['id'].start_with?('l2_remove_'), "删板 ID 不稳定：#{remove_rule['id']}")

      add_learning = { 'rules' => [{
        'pattern' => 'missing:见光板:-', 'count' => 3, 'confidence' => 'medium',
        'conditions' => {},
        'field_changes' => {},
        'board_geometry' => { 'x0' => 1512.5, 'x1' => 1530.5, 'y0' => 18.0, 'y1' => 332.0,
                              'z0' => 18.0, 'z1' => 2680.0 },
        'board_anchored' => { 'y0' => 't', 'y1' => 'back-1t' },
        'sources' => ['cabinet_builder.rb:721']
      }] }
      add_rule = Sulinecad::RuleEngine.propose_from_learning(add_learning)['rules'].first
      assert(add_rule && add_rule['type'] == 'add_board', '缺板未生成补板候选')
      assert(add_rule['scope'] == 'global', '补板候选缺少 global 作用域')
      assert(add_rule['board']['y1'] == 'back-1t', "补板未使用锚点表达式：#{add_rule['board'].inspect}")
      assert(add_rule['board']['x0'].start_with?('fixed('), '无法归纳的面应退回 fixed')
      assert(add_rule['note'].include?('x0'), '固定值面未在说明里点名')

      again = Sulinecad::RuleEngine.propose_from_learning(remove_learning)['rules'].first
      assert(again['id'] == remove_rule['id'], '相同候选的 ID 不稳定')
      results << 'PASS board-actions'

      # 9) 自动筛选高频候选
      learning_result = { 'rules' => [
        { 'pattern' => 'changed:(空名):z0', 'count' => 5, 'confidence' => 'high',
          'conditions' => {}, 'field_changes' => { 'z0' => [0.0, 18.0] } },
        { 'pattern' => 'changed:背板:y1', 'count' => 3, 'confidence' => 'medium',
          'conditions' => {}, 'field_changes' => { 'y1' => [350.0, 402.0] } },
        { 'pattern' => 'changed:底板:x0', 'count' => 1, 'confidence' => 'low',
          'conditions' => {}, 'field_changes' => { 'x0' => [0.0, 18.0] } }
      ] }
      review = Sulinecad::RuleEngine.auto_review(learning_result, write: false)
      assert(review && review['rules'].length == 2, "高频候选筛选错误：#{review && review['rules'].length}")
      assert(review['review']['total'] == 3 && review['review']['qualified'] == 2, '待审统计错误')
      assert(review['rules'].all? { |rule| rule['enabled'] == false }, '待审规则不应启用')
      assert(Sulinecad::RuleEngine.auto_review({ 'rules' => [learning_result['rules'].last] },
                                               write: false).nil?, '低频候选不应进入待审')
      review_path = Sulinecad::RuleEngine.auto_review(learning_result, dir: Dir.tmpdir)['path']
      assert(File.exist?(review_path), '待审文件未写入')
      File.delete(review_path) if File.exist?(review_path)
      results << 'PASS auto-review'

      results.join(' | ')
    ensure
      Sulinecad::RuleEngine.path = old_path
      File.delete(temp) if File.exist?(temp)
    end
  end

  def self.assert(condition, message)
    raise message unless condition
  end
end

$su_rule_engine_test_result = RuleEngineTest.run
