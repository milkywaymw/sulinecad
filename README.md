# Sulinecad

SketchUp 插件：把从 AutoCAD 复制粘贴进来的 2D 立面线框，自动转换成 3D 柜体模型。

支持「从 CAD 粘贴 → 鼠标点击放置 → 自动生成柜体」的一体化流程，也支持直接选中已有线框转换。

> 当前已知问题与待办见 [`TODO.md`](TODO.md)。

## 功能

- **从 CAD 粘贴**：读取 AutoCAD 剪贴板里的 DWG，导入 SketchUp 后跟随鼠标放置；组件名保留 CAD 里的块名（如 `衣柜_2026-12-02-15-54-21`），不再显示临时文件名。
- **闭合线框转柜体**：根据线框自动识别侧板、顶板、底板、横板、背板、格子薄板、见光板。
- **自动分支**：
  - 有选中对象 → 用选中的线框转换
  - 无选中 + 剪贴板有 CAD → 粘贴并跟随鼠标放置，落位后自动转换
  - 都没有 → 提示
- **可配置材质**：柜体主体材质与薄板材质可分别设置，留空则关闭。
- **保留原始线框**：转换后默认保留源线框，便于对照。

## 环境

- SketchUp 2022 / 2024 / 2026（Ruby API）
- Windows（「从 CAD 粘贴」依赖 Win32 剪贴板）

## 安装

1. 下载或克隆本仓库到本地，例如 `D:\plugins\sulinecad`。
2. 在 SketchUp 的 `Plugins` 目录下新建加载器 `sulinecad.rb`：

   ```ruby
   # %APPDATA%\SketchUp\SketchUp 2024\SketchUp\Plugins\sulinecad.rb
   require 'sketchup.rb'
   load 'D:/plugins/sulinecad/sulinecad.rb'
   ```

3. 重启 SketchUp。

## 使用

### 从 CAD 粘贴

1. 在 AutoCAD 中选中图形，`Ctrl+C`。
2. SketchUp 菜单：**扩展程序 → Sulinecad → 从 CAD 粘贴**。
3. 线框跟随鼠标移动，左键点击落位；`Esc` 取消。
4. 落位后弹窗输入柜体深度（默认上次使用的深度），确定后生成柜体；取消则保留线框、不生成。

### 闭合线框转柜体

- 选中线框组件（或线条），菜单：**扩展程序 → Sulinecad → 闭合线框转柜体**。
- 或什么都不选，直接执行：若剪贴板有 CAD 内容会自动粘贴并跟随鼠标放置。

### 查看生成依据

生成柜体时会同时记录一份「生成依据」（存在实例属性 `sulinecad/generation_trace` 里），不占模型体积：

- **查看生成依据**：显示选中柜体用了案例还是基础规则、命中了哪个案例、各候选案例为什么被拒、每块板的坐标与代码来源。
- **点选查看依据**：点柜体里的任意板件，红色高亮板件轮廓、蓝色高亮判定参照线，左上角面板显示一句话原因、实际判断值和来源代码；点柜体本体显示整体摘要。只读，`Esc` 退出。
- **试算对比…**：选中源线框后改一个参数（`depth_mm` / `board_thickness_mm` / `wide_ratio` / `full_ratio`），按当前值和候选值各生成一次并叠加显示：绿=新增、红=消失、橙=移动、灰=未变。只读，固定走基础规则，不写模型。

### 自学习（L2，实验）

两种记样本方式：

- **L2 记录柜体修改**（推荐）：直接选中你手动改过的柜体，插件拿实例里的生成记录和当前板件对比，算出「改了哪块、删了哪块、加了哪块」并存成样本。不用导出报告，重复记录同一柜体会覆盖，不会越记越多。
- **L2 导入纠正报告…**：选一份纠正报告 JSON，把报告和生成时的判定数值一起存进本机样本库（`sulinecad_corrections.json`），然后重新统计。

统计结果包含：

- 样本：来源图名、生成方式、改动字段、当时的判定条件、改到的代码位置。
- 规则候选：按「改动类型 + 变化字段」聚类，给出次数、置信度和涉及代码位置。
- 置信度：同模式 ≥3 次为 `medium`，≥5 次且来源一致为 `high`；`low` 只统计不改规则。
- **L2 学习结果**：查看当前样本数与规则候选。

样本库只在本机，不随仓库分发。

### 结构理解（实验）

独立的 `StructuralAnalyzer` 把正立面线框读成「板件 / 拼接 / 正面区域 / 开放空间」，
用来验证「几何连续不等于同一块板」。它不生成模型，也不影响现有转换。

```bash
ruby tools/analyze_dxf.rb plan.dxf          # 文本摘要
ruby tools/analyze_dxf.rb plan.dxf --json   # 完整报告
```

```ruby
segments = Sulinecad::StructuralAnalyzer.parse_dxf_file('plan.dxf')
report = Sulinecad::StructuralAnalyzer.analyze(segments, depth_mm: 600)
```

典型输出：19 条 LINE → 17 个闭合面 → 6 块板（3 层板 / 1 顶板 / 2 侧板分段）
→ 8 个正面区域 → 3 个开放空间 → 1 处 Y=2127 拼接缝。详见
[`docs/STRUCTURAL_ANALYZER.md`](docs/STRUCTURAL_ANALYZER.md)。

图层带 `门板 / 开门线 / 板件 / 背板` 等语义时优先按图层判断：门扇直接确认，
开门线等标注不参与拓扑；没有图层时退回几何启发式。

同层横板被竖隔板切段时按工艺口径合并成**一块连续板**（`continuous: true`，
分段证据在 `pieces` 里），不再当作拼接；顶板分段仍算真实拼接。
这条规则已接入生成端（v1.53.0）：`CabinetBuilder` 不再把这种横板生成成中间
缺 18mm 的两块，而是一块连续板；零厚度分割线也一并合并。
设置项 `merge_continuous_shelves` 可关闭。

侧板在正立面里可能上宽下窄（下段 50mm、上段 150mm 收口）。v1.54.0 起分析端
把这种「贴外框单侧边、宽度不超过总宽 15%」的竖面仍按同一块侧板处理，
上下两段仍算拼接，不会因为宽度变化把上段丢掉。

v1.56.0 起报告带 `graph`：节点是板件 / 正面区域 / 开放空间 / 拼接组件，
关系是接触 / 拼接 / 围合 / 拼接成员 / 包含，可查询邻居、连通块，以及一个空间的
四边分别由哪些板、哪些 CAD 线围成。v1.56.1 把「外框套内框」的外层环面标为
容器面（`containers`），不再和内部区域重复计面积。

v1.57.0 起生成端可以选择读结构图的拼接结论（设置项 `use_structural_graph`，
**默认关闭**）：侧板上下拼接按图里的缝分段，顶板沿 X 拼成多段时按段生成结构板，
不再只认通宽横线。每块被拆的板都保留拼接边与 Handle 证据；关闭开关即完全回退
旧逻辑。路线图见 [`docs/ROADMAP.md`](docs/ROADMAP.md)。

v1.58.0 起承托板判断开始引用结构图的空间边界（子开关
`structural_support_boards`，默认开启、仅在 `use_structural_graph` 打开时生效）：
能记录「这块承托板对应哪个空间、由哪些板或线围成」，壁龛顶面按空间上边界决定
是否补见光板。门板行底部 / 短门上沿仍保留旧规则，因为开放格与门板的 CAD 线框
可能完全相同。

闭合面遍历用均匀网格索引，密集图纸也能秒级完成：2919 条边的整图 0.9s，
2 万条边的合成网格 0.8s。

在 SketchUp 里选中 CAD 线框，菜单 **扩展程序 → Sulinecad → 结构分析预览** 可只读叠加
显示：蓝=板件、橙=拼接、白=正面、绿=开放、红=歧义；`Esc` 退出，不改模型。

**结构交叉验证**：菜单 **扩展程序 → Sulinecad → 结构交叉验证** 会对模型里的每个 CAD
来源（按 `CadSource` 标记识别，兼容旧 `.dwg` 名称，含改名后的块与嵌套线框）临时生成柜体，
比对「分析端侧板缝」与「生成端侧板断点」，然后立即删除临时柜体。
用于确认理解端和生成端没有各说各话；也可以只选中一个源，只验证它。

### 设置

**扩展程序 → Sulinecad → 设置…**

| 设置项 | 默认值 | 说明 |
| --- | --- | --- |
| 柜体深度 | 350 mm | 沿线框法线方向的深度；放置时弹窗可临时改，默认上次输入值 |
| 板厚 | 18 mm | 所有板件厚度 |
| 名称前缀 | `柜体-` | 生成组件命名 |
| 薄板材质 | `浅灰` | 格子薄板 / 见光板，留空关闭 |
| 柜体材质 | `default` | 实例层主体材质，留空关闭 |
| 保留原始线框 | 开 | 转换后是否保留源线框 |
| 闭合矩形当门 | 开 | 同一位置重复画的闭合矩形视为门/抽屉面；关闭则只按开间推断 |
| 最小尺寸 | 100 mm | 过滤过小线框 |
| 最小面积 | 0.05 m² | 过滤过小闭合区域 |

## 转换规则概览

线框坐标约定：**X = 柜宽，Y = 柜高**，深度沿线框法线方向向后，离地高度固定 317.5 mm。

核心流程：

```
① 定外框 → ② 定侧板 → ③ 定横板/底板 → ④ 填薄板/见光板
```

- 窄条宽度 = 板厚；宽于板厚 = 宽边框，拆成「前饰条 + 结构板」。
- 贴外框左边/右边 = 侧板，上沿 = 顶板，下沿 = 底板，内部 = 横板/隔板。
- 背板夹在两侧板之间，高度止于顶板下沿。
- 侧边线被通宽横线切断时，侧板按段生成。
- 分段侧板下的门板行按上下沿一起判断：开间压在通宽分界上、但上方是完整门板行时，
  这一格是开放壁龛，撤掉前层薄板并补顶面见光板；上方仍是开放搁板时门板留在下方。
- 间距≈板厚的一对局部横线 = 一块横板。
- 薄板只在「上沿有支撑」时生成。

更完整的说明见 [`docs/DESIGN.md`](docs/DESIGN.md)；规则数据表见 [`docs/RULES_AS_DATA.md`](docs/RULES_AS_DATA.md)；
下一步计划与里程碑见 [`docs/ROADMAP.md`](docs/ROADMAP.md)。

## 目录结构

```
sulinecad.rb              入口：注册菜单、加载模块
lib/loop_finder.rb        从边线识别闭合环
lib/structural_analyzer.rb 结构理解：板件 / 拼接 / 正面区域 / 开放空间（纯数据）
lib/structural_graph.rb   结构图：板件 / 区域 / 拼接组件的接触、拼接、围合、包含关系（纯数据）
lib/graph_generation.rb   结构图 → 生成端拆板指令：侧板分段 / 顶板分段（纯数据）
lib/structure_preview_tool.rb 结构理解结果的只读视口预览
lib/structure_cross_check.rb 分析结论 ↔ 生成板件的侧板拼接交叉验证（纯数据）
lib/structure_cross_check_runner.rb 在模型里批量跑交叉验证（临时生成后删除）
lib/cabinet_builder.rb    柜体板件生成规则（算特征与锚点）
lib/rule_engine.rb        规则数据表解释器
sulinecad_rules.json      条件 → 决策规则表（可自动修改/停用/回滚）
lib/settings.rb           默认参数与持久化
lib/clipboard_reader.rb   读取 AutoCAD 剪贴板 DWG
lib/cad_paste.rb          导入、居中、放置流程
lib/placement_tool.rb     鼠标放置工具
lib/case_library.rb       案例库匹配（含拒绝原因记录）
lib/case_template.rb      案例模板回放
lib/generation_trace.rb   生成依据记录与规则解释
lib/trace_inspector_tool.rb 点选查看依据工具
lib/trial_compare.rb      试算对比：两次生成的结果比较
lib/trial_compare_tool.rb 试算对比的只读叠加显示
lib/threshold_learner.rb  阈值学习（可手动覆盖）
lib/l2_trainer.rb         L2 样本导入与规则候选统计
lib/correction_report.rb  纠正报告导出
lib/correction_analyzer.rb 纠正差异分析
lib/debug_log.rb          调试日志
ui/settings_dialog.rb     设置面板
ui/correction_report_dialog.rb 纠正报告面板
test/test_plugin.rb       回归测试
tools/                    离线分析 / 导入脚本（analyze_correction、analyze_dxf、import_corrections、diagnose_match、rule_proposals、rule_review、bench_loop_finder）
docs/                     设计文档、修改机制、自学习方向、结构理解
TODO.md                   待办 / 已知问题
```

## 开发与测试

测试脚本需要在 SketchUp 控制台运行，并依赖一个包含源线框与理想柜体的本地 `.skp` 模型（该模型含真实图纸，**未包含在本仓库中**）：

```ruby
load '<项目目录>/test/test_plugin.rb'
SulinecadTest.run
```

调试日志默认写入系统临时目录下的 `sulinecad_debug.log`。

日常修改、测试、发布流程见 [`docs/WORKFLOW.md`](docs/WORKFLOW.md)。

## 许可

[MIT](LICENSE)
