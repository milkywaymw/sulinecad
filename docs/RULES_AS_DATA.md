# 规则数据表（Rules as Data）

把「条件 → 决策」从 Ruby 代码搬到 JSON。代码只负责算特征和锚点数值，
规则表负责判断和选几何。这样规则可以自动修改、审核和回滚，不需要 AI 改代码。

## 文件

- `sulinecad_rules.json`：规则表
- `lib/rule_engine.rb`：读取规则表、求值条件、执行动作
- `test/test_rule_engine.rb`：纯数据测试

## 规则格式

```json
{
  "schema": 1,
  "rules": [
    {
      "id": "唯一标识",
      "type": "set | add_board | remove_board | set_field",
      "enabled": true,
      "when": {
        "all": [
          { "f": "特征名", "op": "eq", "v": true },
          { "f": "数值特征", "op": "gte", "v": 18 }
        ]
      },
      "set": { "value": "锚点表达式" },
      "board": {
        "name": "板件名",
        "x0": "锚点表达式", "x1": "...",
        "y0": "...", "y1": "...",
        "z0": "...", "z1": "..."
      }
    }
  ]
}
```

- `when` 支持 `all` / `any` / `not`，比较符：`eq` / `ne` / `gt` / `gte` / `lt` / `lte` / `truthy` / `falsy`
- `set`：条件成立时返回锚点表达式的值，代替代码里的三元判断
- `add_board`：条件成立时追加一块板；几何用锚点表达式，单位与 `add_box` 一致（英寸）
- `remove_board`：条件成立时**不生成**这块板，用板件选择器定位
- `set_field`：按**板件选择器**匹配，改写已有板件的字段（由 L2 候选生成，默认停用）
- `RuleEngine.choose(ids, ...)`：按顺序取第一个命中的 `set` 规则，都不命中用
  `default`；用于「宽边框 → 分段 → 内缩」这类多级三元判断
- `enabled: false` 可停用单条规则，立即回退原代码路径

### 内置规则与学习规则

`add_board` 规则分两种执行位置：

- 带 `id` 的内置规则（顶部饰条、顶横板、底部饰条）由代码在对应位置调用
  `RuleEngine.boards(ids: [...])` 执行，保证只生成一次；
- 学习出来的补板规则带 `"scope": "global"`，在 `CabinetBuilder` 主结构生成完之后
  统一追加。没有 `scope` 的规则不会被这个全局入口重复执行。

### 板件选择器（`set_field` 的 `board`）

一个柜里常有五块同名「横向板」，只按名字匹配会一起改。选择器支持三种写法，可组合：

```json
{ "name": "横向板" }
{ "name": "横向板", "nth": 2 }
{ "name": "横向板", "where": [{ "field": "z0", "op": "eq", "value": "top" }] }
```

- `name`：板名；留空表示不按名字筛
- `nth`：同名板里第几块（按生成顺序，从 1 开始）。依赖生成顺序，优先用 `where`
- `where`：按板**自身坐标**筛，`value` 是锚点表达式，比较容差 0.5mm

空选择器 `{}` 不匹配任何板，避免规则误伤全柜。

## 已迁移的判断

| id | 类型 | 条件 | 动作 |
| --- | --- | --- | --- |
| `back_panel_inset` | set | 左侧无线框、右侧有、且无内部竖分隔 | 背板 x0 贴外框边缘 |
| `bottom_band_trim` | add_board | `symmetric_end_bands == true` | 柜底加一块下前饰条 |
| `top_board_x0_split` | set | `wide_left && split_sides` | 顶横板 x0 从左侧板外边起 |
| `top_board_x0_inset` | set | `wide_left && inset_left` | 顶横板 x0 收进左侧板内边 |
| `top_board_x0_wide` | set | `wide_left` | 顶横板 x0 覆盖左侧板厚度 |
| `top_board_x1_inset` | set | `wide_right && inset_right` | 顶横板 x1 收进右侧板内边 |
| `top_board_x1_wide` | set | `wide_right` | 顶横板 x1 覆盖右侧板厚度 |
| `top_trim_wide` | add_board | `wide_top` | 顶部前饰条（通宽、前 18mm） |
| `top_board_wide` | add_board | `wide_top` | 后层顶横板（从 `top_board_x0/x1` 起） |
| `top_board_normal` | add_board | `!wide_top` | 通宽顶横板（侧板止于其下沿时） |

`x0` 三条按 `choose` 顺序判定，因此分段优先于内缩；`x1` 同理。
顶部板件用 `RuleEngine.boards(ids: [...])` 执行，ID 限定在当前代码位置，
避免一条规则被多处重复生成。

迁移前后在当前 37 个来源上逐块比对，**板件零差异**（A/B：旧代码 vs 新代码）。

## 为什么这样能自动修改规则

L2 学到的结果是「条件 + 改动字段 + 代码来源」。规则数据化后，它的落地方式从
「改 `cabinet_builder.rb`」变成「往这个 JSON 加/改一行」：

- 不需要 AI 生成代码
- 生效/回退就是改 `enabled`
- 审核只看一行 JSON diff
- 跑回归时可先 `enabled: false` 做 A/B

### 从 L2 生成候选行

```bash
ruby tools/rule_proposals.rb
```

读取 `sulinecad_corrections.json` 的 `learning` 结果，把每条候选转成一条规则
（**`enabled: false`**），写到 `cache_dir/rule_proposals_*.json`。按差异类型分三种：

| 差异 | 生成 | 说明 |
| --- | --- | --- |
| `changed`（板还在，尺寸变了） | `set_field` | 改写字段 |
| `extra`（生成有、纠正后没有） | `remove_board` | 条件命中时不生成 |
| `missing`（纠正后有、生成没有） | `add_board` + `scope: global` | 主结构之后补一块 |

候选的字段值优先用 L2 归纳出的**锚点表达式**：同一处修正在多个不同尺寸的柜体上
出现时，程序把「改后的毫米值」和柜体尺寸对比，能对上同一个锚点（`top`、`floor`、
`back`、`t` …）加同一个偏移就输出表达式，换尺寸后仍然成立。归纳不出跨尺寸关系时
才退回 `fixed(...)`，并在 `note` 里点名哪几个字段需要人工改成表达式。

补板 / 删板同样用锚点定位：删板必须有 `where`，否则会按板名删掉全柜同名板，
这种情况直接不生成候选；补板的六个面逐个尝试归纳，归纳不出的面退回 `fixed`。

候选 ID 是内容哈希（`l2_set_xxxxxxxx` / `l2_remove_...` / `l2_add_...`），
同样的纠正重复学习会得到同一个 ID，启用状态可以跟着规则走，不会整体重新编号。

条件只保留「组内恒定、且在整个样本库里会变化」的特征：全库都一样的值
（比如默认 `wide_ratio`）不区分任何柜子，留着只会让规则更难命中。
样本少于 3 个时无法判断区分度，保持原样。

审核流程：确认字段与选择器 → 复制到 `sulinecad_rules.json` → 置 `enabled: true`
→ 跑下面的回归验证。选择器写法见上文「板件选择器」。

每个 L2 样本还带 `snapshot`（源线框、生成/纠正后的板件、关键设置），所以候选可以
离线复算，不依赖当时的模型或报告文件。

### 自动待审文件

`L2Trainer.learn` 完成后会调用 `RuleEngine.auto_review`：只保留 **≥3 个样本、
置信度 medium 以上**、且能转成规则的候选，写到
`cache_dir/rule_review_*.json`。没有达标候选时不落文件；待审规则一律
`enabled: false`，不会自动生效。

```bash
ruby tools/rule_review.rb                # 默认 ≥3 / medium
ruby tools/rule_review.rb --min-count 2  # 放宽阈值
```

正式规则表里目前没有任何 `set_field` / `remove_board` / `scope: global` 的
`add_board` 规则，所以这几条路径对现有生成结果是空操作
（已用 42 个来源回归验证零差异）。

### 规则回归验证

改规则前后各跑一次回归 dump（同一模型、同一设置），再逐板对比：

```bash
ruby tools/compare_regression.rb before.json after.json --allow 本次要修的来源
```

除 `--allow` 列出的来源外，任何来源的板件数量、名称、材质或六个面坐标变化都算
退化，退出码 1。只比数量不够：这个工具逐块比坐标，位置差 0.01mm 也会报出来。
纯数据实现（`lib/rule_validator.rb`），不需要 SketchUp，可以放进 CI。

来源集合本身的变化（模型里增删了 DWG）只提示不判失败——那是换了输入，不是规则退化。

## 当前边界

- 支持 `set` / `add_board` / `remove_board` / `set_field` 四类动作
- 过程性逻辑（遍历 face、切分线段、补双横线等）仍留在 `CabinetBuilder`，
  它们产出的是**特征**，正好作为规则表的输入
- 新增规则必须先做试算对比 + 回归，确认零误伤才启用
- 锚点归纳只覆盖生成端已提供的锚点（`top` / `floor` / `back` / `front` /
  `outer_x0` / `outer_x1` / `t`）；贴内边、贴某块板这类关系仍要人工改
- 条件归纳只能判断「这个特征在样本库里变不变」，还不能自动组合多个特征
  （`any` / `not` 目前要人工写）

## 验证

```bash
ruby -e 'load "test/test_rule_engine.rb"; puts $su_rule_engine_test_result'
ruby -e 'load "test/test_l2_anchors.rb"; puts $su_l2_anchors_test_result'
ruby -e 'load "test/test_rule_validator.rb"; puts $su_rule_validator_test_result'
```

然后跑全量测试 + `use_cases => false` 的板件回归 diff。
