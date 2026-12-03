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
      "type": "set | add_board",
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
- `set_field`：按板名匹配，改写已有板件的字段（由 L2 候选生成，默认停用）
- `RuleEngine.choose(ids, ...)`：按顺序取第一个命中的 `set` 规则，都不命中用
  `default`；用于「宽边框 → 分段 → 内缩」这类多级三元判断
- `enabled: false` 可停用单条规则，立即回退原代码路径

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

读取 `sulinecad_corrections.json` 的 `learning` 结果，把每条候选转成一行
`set_field` 规则（**`enabled: false`**），写到 `cache_dir/rule_proposals_*.json`。
候选里的字段值是样本实测毫米，转成英寸 `fixed(...)`；人工审核时再改成锚点表达式，
确认后复制到 `sulinecad_rules.json` 并把 `enabled` 置为 `true`。

### 自动待审文件

`L2Trainer.learn` 完成后会调用 `RuleEngine.auto_review`：只保留 **≥3 个样本、
置信度 medium 以上**、且能转成 `set_field` 的候选，写到
`cache_dir/rule_review_*.json`。没有达标候选时不落文件；待审规则一律
`enabled: false`，不会自动生效。

```bash
ruby tools/rule_review.rb                # 默认 ≥3 / medium
ruby tools/rule_review.rb --min-count 2  # 放宽阈值
```

正式规则表里目前没有任何 `set_field` 规则，所以 `add_box` 的字段改写是空操作，
不影响现有生成结果（已用 32 个来源回归验证零差异）。

## 当前边界

- 支持 `set` / `add_board` / `set_field` 三类动作
- 过程性逻辑（遍历 face、切分线段、补双横线等）仍留在 `CabinetBuilder`，
  它们产出的是**特征**，正好作为规则表的输入
- 新增规则必须先做试算对比 + 回归，确认零误伤才启用

## 验证

```bash
ruby -e 'load "test/test_rule_engine.rb"; puts $su_rule_engine_test_result'
```

然后跑全量测试 + `use_cases => false` 的板件回归 diff。
