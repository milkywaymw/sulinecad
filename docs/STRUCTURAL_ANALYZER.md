# 结构理解引擎（Structural Analyzer v1.0）

把 CAD 正立面线框读成「板件 / 拼接 / 正面区域 / 开放空间」的独立分析模块。
它**不生成三维柜体**，也不修改 `CabinetBuilder`；先验证理解结果，之后再逐步接管旧的生成判断。

核心动机来自一个真实案例：右侧板在几何上连续，但实际是**上下两块独立板件**在 Y=2127 拼接。
由此确定五条原则：

1. 几何线条不等于板件；
2. 闭合面不等于空间；
3. 连续几何不等于同一块实体板；
4. 同一条线可以具有不同的结构语义；
5. 一个逻辑组件可以由多块实际板件拼接组成（BoardAssembly）。

## 位置与依赖

```
lib/structural_analyzer.rb      结构理解引擎（纯 Ruby，不依赖 SketchUp）
lib/structural_graph.rb         结构图：接触 / 拼接 / 围合 / 包含（纯数据）
lib/graph_generation.rb         结构图 → 生成端拆板指令（纯数据）
lib/loop_finder.rb              复用：端点合并、T 型交点切分、平面闭合面遍历
tools/analyze_dxf.rb            离线 CLI：DXF → 结构报告
test/test_structural_analyzer.rb Golden Test 001（纯数据，不需要模型）
test/test_structural_graph.rb   结构图测试（纯数据，不需要模型）
test/test_graph_generation.rb   拆板指令翻译测试（纯数据，不需要模型）
```

`LoopFinder.find_faces` 已经解决了「CAD 线条在 T 型交点处未打断」的问题，所以
`StructuralAnalyzer` 直接复用它得到最小闭合面，再在闭合面之上做板件 / 拼接 / 区域分类。

## 输入

线段数组，单位毫米，正立面坐标：

```ruby
segments = [
  { handle: '61', layer: '0', x1: 2050.0, y1: 2840.0, x2: 2050.0, y2: 0.0 },
  [[0.0, 0.0], [2050.0, 0.0]]   # 也接受纯坐标
]
report = Sulinecad::StructuralAnalyzer.analyze(segments, depth_mm: 600)
```

默认把线框左下角平移到原点（`normalize_origin: true`），输出坐标与正立面坐标一致；
传 `normalize_origin: false` 保留原始坐标。

DXF 可以直接读（v1.0 只解析 `LINE` 实体）：

```bash
ruby tools/analyze_dxf.rb plan.dxf
ruby tools/analyze_dxf.rb plan.dxf --json > report.json
```

```ruby
segments = Sulinecad::StructuralAnalyzer.parse_dxf_file('plan.dxf')
```

## SketchUp 内预览（v1.49.0）

菜单：**扩展程序 → Sulinecad → 结构分析预览**。选中 CAD 线框组件后执行，
视口里只读叠加显示分析结果，`Esc` 退出，不修改模型：

- 蓝色：识别出的板件
- 橙色：拼接缝
- 白色：正面区域候选
- 绿色：开放空间
- 红色：有歧义的窄板

左上角面板同时显示线段 / 闭合面 / 板件 / 拼接 / 正面 / 开放 / 歧义的数量与板件列表。
实现是 `lib/structure_preview_tool.rb`，只读 `Sketchup::View#draw`，不往模型里写几何。

```ruby
result = Sulinecad::StructurePreview.analyze   # 只分析，不激活工具
Sulinecad::StructurePreview.run                # 分析并进入预览
```

## 输出

```json
{
  "schema": 1,
  "units": "mm",
  "input":   { "segments": 19, "handles": ["61", "..."], "bounds": { "x0": 0, "x1": 2050, "y0": 0, "y1": 2840 } },
  "normalized": { "vertices": 31, "faces": 17 },
  "boards": [
    { "id": "b1", "kind": "right_side", "orientation": "vertical",
      "x0": 2000, "x1": 2050, "y0": 2127, "y1": 2840,
      "width": 50, "height": 713, "thickness": 50, "depth": 600,
      "handles": ["61", "63", "6D", "6F"], "face": 0 }
  ],
  "assemblies": [
    { "role": "right_side_panel", "orientation": "vertical",
      "parts": ["b2", "b1"],
      "joints": [
        { "type": "edge_to_edge", "axis": "y", "position": 2127,
          "x0": 2000, "x1": 2050, "parts": ["b2", "b1"], "handles": ["6F"] }
      ] }
  ],
  "facades":  [ { "type": "facade", "x0": 0, "x1": 500, "y0": 2127, "y1": 2770, "width": 500, "height": 643, "handles": ["..."] } ],
  "openings": [ { "type": "open",   "x0": 1500, "x1": 2000, "y0": 780, "y1": 1230, "width": 500, "height": 450, "handles": ["..."] } ],
  "containers": [],
  "counts":   { "segments": 19, "faces": 17, "boards": 6, "shelves": 3, "tops": 1,
                "side_parts": 2, "facades": 8, "openings": 3, "containers": 0,
                "assemblies": 1, "joints": 1 },
  "uncertainties": [ { "kind": "facade", "face": 3, "reason": "正面区域：是门扇还是封板，需要门板材质/规则确认" } ],
  "graph":    { "schema": 1, "nodes": ["..."], "edges": ["..."], "components": ["..."],
                "enclosures": ["..."], "warnings": ["..."], "counts": { "boards": 6, "joints": 1 } }
}
```

## 判定规则（v1.0）

| 步骤 | 规则 | 代码 |
| --- | --- | --- |
| GeometryNormalizer | 合并端点、去重、去零长度 | `normalize` / `dedupe` |
| TopologyBuilder | T 型交点切分 + 半边遍历闭合面 | `LoopFinder.find_faces` |
| BoardExtractor | 短边 ≤ 80mm、长宽比 ≥ 3、长边 ≥ 100mm 的闭合面当板件；贴外框单侧边、宽度 ≤ 总宽 15% 的竖面也算侧板（v1.54.0） | `board_face?` / `side_face?` |
| 板件分类 | 横带厚 ≤ 25mm → 层板；贴顶 → 顶板；竖带贴左右外框 → 侧板 | `board_kind` |
| 连续板合并 | 同层横板被竖隔板切段 → 合并为一块连续板（v1.52.0） | `merge_continuous_panels` |
| OpeningAnalyzer | 大面与层板共享水平边、且不在最低层板之下 → 开放空间 | `open_space?` |
| FacadeAnalyzer | 图层标明门板 → 门扇；否则其余大面 → 正面区域候选（封板待定） | `classify_large` |
| ContainerSplitter | 严格包含另一个大面的外框环面 → 容器面，不计入正面 / 开放空间（v1.56.1） | `split_container_faces` |
| 图层语义 | 门板 / 背板 / 板件 / 见光板 / 开门线 / 五金 / 范围框 | `layer_role` |
| JointDetector | 同 x 范围相邻的竖板 / 同 y 范围相邻的横板 → 拼接组件；左右侧板按左右分组，不要求两段 x 范围相同（v1.54.0） | `detect_joints` |
| ParameterResolver | 补 `depth`（来自 `depth_mm`），缺失项进 `uncertainties` | `depth_option` |
| StructuralInference | 汇总统计、歧义项、保留 Handle 证据 | `counts` / `uncertainties` |

板件坐标是**正立面投影**，不包含柜体深度；`depth` 由参数补充。
侧板的「厚度」是正立面可见宽度（本例 50mm），不是板厚。

### 为什么能区分「开放格」和「门板」

纯正立面无法判断一个大面到底有没有门，所以没有图层时只做**候选分类**：

- 与层板共享水平边、且位于最低层板之上的大面 → 开放空间；
- 其余大面 → 正面区域，并在 `uncertainties` 里注明「是否门扇需门板规则确认」。

这是保守做法：宁可把门板标成「待确认」，也不擅自决定。

### 图层语义（v1.51.0）

CAD 图层能直接说明构件语义时，按「块名 → 图层 → 几何」的优先级先看图层。
图层名里带关键词即可识别（大小写不敏感）：

| 图层关键词 | 角色 | 行为 |
| --- | --- | --- |
| `门板` / `door` | `door` | 直接判为门扇，`certain: true`，不再进 `uncertainties` |
| `开门线` / `开向` / `swing` | `swing` | 标注线，**不参与**闭合面与板件拓扑 |
| `背板` / `back` | `back` | 不参与正面区域 / 开放空间分类 |
| `板件` / `panel` | `panel` | 板件带 `layer_role: panel` |
| `见光板` / `visible` | `visible` | 板件带 `layer_role: visible` |
| `五金` / `hardware` | `hardware` | 标注，不参与拓扑 |
| `范围框` / `范围填充` / `frame` | `frame` | 标注，不参与拓扑 |

关键点：`开门线` 这类标注必须先剔除，否则一条从门角到门心的斜线会把门扇切成
两个三角形。剔除后门扇保持一个完整面。`input.annotations` 记录被剔除的标注数量。

没有可识别图层时完全退回几何判断，行为与 v1.0 一致。

### 连续板（v1.52.0）

工艺口径：**同层横板被竖隔板切段时，是一块连续板**（原 `panel_assembly` 语义）。

分析端把这种横板合并成一块逻辑板，不再产出 `panel_assembly` 拼接：

- `continuous: true`，`pieces` 保留每段的 `face` / `x0` / `x1` / `width` 证据；
- `counts.continuous_panels` 统计连续板数量；
- 两种情况都合并：① 两段直接相接（零厚度分割线）；② 中间正好隔着一块竖隔板
  （隔板占满空隙且覆盖板厚）；
- **顶板（`top`）不合并** —— 顶板分段通常是真实的板件拼接，仍输出 `top_panel`；
- 传 `merge_continuous_panels: false` 可回到旧行为（两块 + `panel_assembly`）。

### 变宽度侧板（v1.54.0）

正立面里侧板不一定始终 18 / 50mm 宽：下段可能是 50mm 的结构侧板，上段加宽到
150mm 做收口或见光面。旧版只认短边 ≤ 80mm 的窄带，上段整块被丢弃，侧板只剩
下段，拼接也随之消失。

现在补一条 `side_face?`：**贴外框单侧边、竖直（高 > 宽）、高度 ≥ 100mm、
宽度 ≤ 总宽 15%** 的面同样当侧板。三条边界保证不误判：

- 整面大板同时贴左右两条边 → `touches_left ^ touches_right` 为假，不算侧板；
- 图层已标明 `门板` / `背板` → 直接排除，窄高门扇不会被当成侧板；
- 超过总宽 15% 的竖面仍留给正面区域，不硬当侧板。

拼接分组也改了：左右侧板按 `left_side` / `right_side` 分组，而不是按精确
`x0..x1`。这样 50mm + 150mm 两段仍归到同一侧，缝位置照常输出。

### 容器面（v1.56.1）

外框线如果围出一个比内部更大的闭合环面（典型是「外框套内框」、内框没有和
外框连线），这个环面既不是板件，也不该和内部区域重复计面积。旧版会把它当成
正面区域，区域总面积可以超过柜体本身。

现在按面积从大到小检查：**严格包含另一个大面**的面标成 `containers`，
不再进 `facades` / `openings`：

- 只包含一块浮板（如悬空层板）、不包含其它大面的外框仍按正面区域处理；
- 嵌套多层时，每一层包含者都会标成容器，最内层才是区域；
- `detect_containers: false` 可回退旧行为；
- 结构图里容器是 `container` 节点，用 `inside(kind: container)` 指向被包含区域，
  但不参与空间边界计算。

## 结构图（v1.56.0）

分析结果里的 `graph` 把这些列表连成可查询的关系图（`lib/structural_graph.rb`，
纯数据）。它只「描述关系」，不参与生成决策。

### 节点

| type | 含义 | id |
| --- | --- | --- |
| `board` | 板件 | 板件 `id`（如 `b1`） |
| `facade` | 正面区域 | `f<face>` |
| `opening` | 开放空间 | `o<face>` |
| `container` | 外框容器面（v1.56.1） | `k<face>` |
| `assembly` | 拼接组件 | `a<n>` |

节点带 `bbox`、`subtype`（板件类型 / 门扇 / 开放）、`evidence`（`handles` +
`entity_ids`）。板件节点另有 `continuous`。

### 关系（edge）

| type | 含义 | 说明 |
| --- | --- | --- |
| `contact` | 板件接触 | 边贴边或角相接；完全重叠记为 `kind: overlap` 并出告警 |
| `joint` | 拼接 | 复用 `assemblies.joints`，带 `axis` / `position` / `assembly` |
| `bounds` | 空间边界 | 某空间的左 / 右 / 底 / 顶由哪块板围成，带 `side` |
| `member` | 拼接成员 | 拼接组件 → 成员板件 |
| `inside` | 包含 | 嵌套区域 / 区域内浮板 / 容器面包含区域；**不算边界** |

`enclosures` 逐个空间记录四边：

```json
{
  "region": "o6", "type": "opening",
  "sides": {
    "left":  { "boards": ["b2"], "handles": ["63","64"], "entity_ids": [] },
    "right": { "boards": ["b1"], "handles": ["61"], "entity_ids": [] },
    "bottom": { "boards": [], "handles": ["6A"], "entity_ids": [] },
    "top":    { "boards": ["b4"], "handles": ["72"], "entity_ids": [] }
  },
  "complete": true, "board_complete": false,
  "missing": [], "board_missing": ["bottom"]
}
```

- `complete`：四边至少有一条 CAD 线或一块板；
- `board_complete`：四边都由板件围成（单线画的隔板只有线段证据，会是 `false`）；
- `missing` / `board_missing`：缺线 / 缺板的边。

### 连通块与告警

- `components`：按 `contact` / `joint` 求连通块，标出 `isolated`（只有一块板）；
- `counts`：节点 / 关系 / 连通块 / 空间 / 完整围合等计数；
- `warnings`：`board_overlap`（板件重叠）、`incomplete_enclosure`（空间边界不全）。

### 查询辅助

```ruby
graph = report['graph']
Sulinecad::StructuralGraph.neighbors(graph, 'b1', types: ['contact'])
Sulinecad::StructuralGraph.component_of(graph, 'b1')
Sulinecad::StructuralGraph.enclosure_of(graph, 'o6')
Sulinecad::StructuralGraph.summary(graph)
```

`StructuralAnalyzer.summary(report)` 会在末尾追加一行结构图摘要。

### 边界与限制

- 嵌套的孤立闭合面用 `inside` 表达，不会重复算成外层空间边界；
- 单线画的竖隔板不是板件，所以有些空间只有线段证据、没有板件节点；
- 整图平面图（几千条边）可以分析，但耗时明显高于单个柜体，日常流程用不到；
- 结构图目前不改变 `CabinetBuilder` 的任何生成结果，接管计划见
  [`ROADMAP.md`](ROADMAP.md) 的 M3。

## Golden Test 001

**四开间衣柜 + 右侧三层开放格 + 拼接侧板**（19 条原始 LINE）。

| 检查项 | 期望 | 结果 |
| --- | --- | --- |
| 原始 LINE 实体 | 19 | ✅ 19 |
| 归一化闭合面 | 17 | ✅ 17 |
| 18mm 层板 | 3 | ✅ 3（500×18） |
| 2000×70 顶板 | 1 | ✅ 1 |
| 右侧上、下独立板件 | 2 | ✅ 2（713 / 2127） |
| Y=2127 拼接位置 | 1 | ✅ 1（Handle `6F`） |
| 不合并上下侧板 | 是 | ✅ 是 |
| 正面区域 | 8 | ✅ 8 |
| 开放空间 | 3 | ✅ 3（净高 427.79 / 433.21 / 450） |
| 容器面 | 0 | ✅ 0（外框被内部线打断） |
| 保留 LINE Handle | 是 | ✅ 板件、区域、拼接缝都带 Handle |

```bash
ruby -e 'load "test/test_structural_analyzer.rb"; puts $su_structural_analyzer_test_result'
# PASS segments | PASS faces | PASS shelves | PASS top | PASS side-parts | PASS joint |
# PASS not-merged | PASS facades | PASS openings | PASS handles | PASS no-false-joint |
# PASS dxf | PASS normalize-origin | PASS split-top | PASS split-side |
# PASS door-layer | PASS facade-uncertain | PASS board-layer | PASS swing-annotation |
# PASS continuous-shelf | PASS continuous-zero-split | PASS merge-toggle | PASS wide-side |
# PASS entity-evidence | PASS structural-graph | PASS container-face

ruby -e 'load "test/test_graph_generation.rb"; puts $su_graph_generation_test_result'
# PASS side-splits | PASS top-parts | PASS split-segments | PASS dedupe | PASS empty
```

反例也覆盖了：没有拼接缝的侧板仍是 **1 块**，不会凭空拆成两块（`PASS no-false-joint`）。

另外几组几何：
- **分段顶板**（`PASS split-top`）：顶板沿 X 方向分成两块，输出 1 个 `top_panel`
  拼接组件 + 1 条 `axis=x` 的缝；顶板不合并。
- **三段侧板**（`PASS split-side`）：侧板被两条横线分成三段，输出 1 个
  `right_side_panel` 组件 + 2 条缝（800 / 1400）。
- **连续层板**（`PASS continuous-shelf`）：18mm 竖隔板把层板切成两段，合并成
  1 块 1000mm 宽连续板，`pieces` 保留 2 段证据，不再产生 `panel_assembly`。
- **零厚度分割线**（`PASS continuous-zero-split`）：两段直接相接也合并。
- **关闭合并**（`PASS merge-toggle`）：`merge_continuous_panels: false` 回到旧行为。
- **变宽度侧板**（`PASS wide-side`）：右侧下段 50mm、上段 150mm，识别为同一侧
  两段，缝在 2127；同形状但图层是门板时不会被当成侧板。
- **结构图**（`PASS structural-graph`）：板件 / 拼接 / 区域 / 开放空间的节点与关系
  计数和金标准一致，加 `entity_id` 不改变图结构；独立测试 `test/test_structural_graph.rb`
  覆盖接触 / 拼接 / 嵌套 / 门扇 / 连续板 / 查询辅助 / 空输入（8 项）。
- **容器面**（`PASS container-face`）：外框套内框时只保留内层正面区域，
  面积不超过外框；`detect_containers: false` 回退为 2 个正面区域。

## 与现有生成端的关系

在 Golden Test 001 上，现有 `CabinetBuilder` **已经**会按通宽横线拆分侧板：右侧输出
2 块 `右侧板` + 2 块 `前饰条`，都在 Y=2127 断开。也就是说，这个案例的生成结果与
`JointDetector` 的结论一致——引擎当前的价值是**验证和诊断**，不是修补一个错误。

真正的差距在更一般的拼接：生成端目前只按 `full_width_splits` 拆，遇到「不是通宽线、
但两块板确实拼接」的情况还需要 `BoardAssembly` 来补。接管前先做交叉验证，避免
「分析对了、生成却改了别的」。**已接入的一条（v1.53.0）**：连续层板。`CabinetBuilder` 在 `local_strips` 阶段调用
`merge_continuous_strips`，把同一 y 范围、从左到右相邻的两段横板合并成一段：

```text
CAD：  [0 .. 491] 18mm竖隔板 [509 .. 1000]
改前：  中间横板 0..491  +  中间横板 509..1000   （中间缺 18mm）
改后：  中间横板 0..1000                          （一块连续板）
```

两段直接相接（零厚度分割线）同样合并；间隔更大、不同层、两段重叠都不合并。
设置项 `merge_continuous_shelves` 默认开启。
42 个真实来源 A/B 对比 **0 处变化**（现有图纸没有这种切段横板）。
其余结构结论默认仍只做识别与验证，不接管生成。

**第二条（v1.57.0，M3-1，默认关闭）**：拼接组件 → 生成端拆板。
新增 `lib/graph_generation.rb`，只翻译两类能稳定定位的拼接：

| 分析端 | 生成端 | 说明 |
| --- | --- | --- |
| `left/right_side_panel` 的 `y` 拼接 | 侧板分段 | 缝不再要求是通宽横线 |
| `top_panel` 的 `x` 拼接 | 顶板分段 | 每段都按结构板生成 |

`split_segments` 把拼接位置并进已有分段：已经存在的边界（容差 0.6mm）不会重复切，
所以同一块板不会被 `full_width_splits` 和拼接缝各拆一次。

入口是设置项 `use_structural_graph`（默认 `false`，设置面板可勾选）：

- 关闭时 `CabinetBuilder` 完全走旧路径，逐板结果不变；
- 打开后侧板分段读图里的拼接边；顶板沿 X 拼成多段时按段生成结构板，
  不再把顶带误生成成格子薄板；
- 分析失败或线段超过 1500 条时自动跳过，回退旧逻辑；
- 每块被拆的板在 `GenerationTrace` 里记录拼接边位置、Handle 与分段范围。

105 个真实来源逐板 A/B（排除 2 张整图）**0 变化 / 0 异常**；开关打开对普通柜体
只增加约 20ms（结构分析）。测试：`test/test_graph_generation.rb`（5 项，纯数据）、
`test/test_graph_split.rb`（3 项，SketchUp）。逐板 A/B 脚本：
`tools/structural_graph_ab.rb`。

**第三条（v1.58.0，M3-2 第一步）**：空间边界 → 承托板证据。
`GraphGeneration.enclosure_regions` 把 `enclosures` 的四边板件、Handle、
`entity_ids`、`board_missing` 和区域包围盒交给生成端；生成端在承托板 / 短门 /
壁龛判断处写 `structural_support_board` trace，能定位到「哪一块空间、哪条边、
由哪些板或线围成」。子开关 `structural_support_boards`（默认开启，仅在
`use_structural_graph` 打开时生效）可单独关闭；壁龛顶面见光板已按空间上边界
判断。门板行底部 / 短门上沿暂不接管：107 个真实来源调研中 42 处候选生成端
全部已有板（gap=0），且开放格与门板线框可能完全相同，直接按 `board_missing`
会误删 `A$Ce10235e3.DWG` 顶部短门承托板。逐板 A/B 105 个可比来源
**0 变化 / 0 异常**。

## 交叉验证（分析 vs 生成）

`lib/structure_cross_check.rb` 把两边的结论放在一起比：

- **分析端**：每条 `*_side_panel` 拼接缝的高度；
- **生成端**：`左侧板` / `右侧板` 相邻板件的断点高度（宽边框拆 18mm 前饰条 +
  18mm 结构板时，按 X 范围分组，断点取并集）。

判定只看侧板拼接，不比较板件总数：

| 情况 | 结论 |
| --- | --- |
| 分析有缝、生成没断开 | `joint_not_generated`（生成端漏拆） |
| 生成断开、分析没有缝 | `split_not_analyzed`（生成端多拆） |
| 分析识别到侧板、生成 0 块 | `side_missing`（生成端漏板） |
| 分析没识别到侧板 | 跳过断点比较（生成端可能补了图中未画的内边线） |

`panel_assembly`（同层横板被竖板切成两段）**不算**侧板拼接，不参与比较。
v1.52.0 起这类横板在分析端已按工艺口径合并成一块连续板，`panel_assembly` 不再出现。

SketchUp 里：**扩展程序 → Sulinecad → 结构交叉验证**。对每个 CAD 来源临时生成
柜体、比对、立即删除，模型保持原样；也可只选中一个源验证单个柜体。
来源识别走 `CadSource`（兼容旧 `.dwg` 名称，边数按递归统计，嵌套块也能验证）。
实现是 `lib/structure_cross_check_runner.rb`。

```ruby
result = Sulinecad::StructureCrossCheck.check(segments_mm, boards)
Sulinecad::StructureCrossCheck.report(result)
```

纯数据测试（7 项）：

```bash
ruby -e 'load "test/test_structure_cross_check.rb"; puts $su_structure_cross_check_test_result'
# PASS consistent | PASS merged-side | PASS extra-split | PASS tolerance |
# PASS empty | PASS ignore-panel-assembly | PASS report
```

真实数据（105 个 CAD 来源，v1.54.1）：**103 通过、0 不一致、2 跳过**（两张整图
平面图，2919 / 4055 条边，超过 400 条边的语义门槛）。
来源按 `CadSource` 标记识别（兼容旧 `.dwg` 名称），边数按递归统计，
改名后的块和只有嵌套线框的根组件不会被漏掉。

来源身份证据（v1.55.0）：`LoopFinder.collect_edges` 可同步收集每条 SketchUp 边的
`persistent_id`，报告在 `input` / `boards` / `facades` / `assemblies` / `joints`
里输出 `entity_ids`。它与 DXF 的 `handles` 分开保存，不互相冒充；纯数据测试
`test/test_structural_analyzer.rb` 共 24 项（新增 `entity-evidence`）。

## 当前局限

- 只解析 DXF 的 `LINE`，不支持 `LWPOLYLINE` / `POLYLINE` / 圆弧 / 块参照；
- 板件判定依赖正立面窄带启发式，斜线、异形板、非常规比例需要更多规则；
- 「开放空间 vs 门板」只按层板关系推断，最终仍需门板材质/规则确认；
- 拼接只识别「同一条线上相邻」，不判断对接/搭接/连接件等工艺；
- 只有「连续层板」默认接入 `CabinetBuilder`（v1.53.0）；拼接拆板（v1.57.0）
  与承托板空间证据（v1.58.0）需打开 `use_structural_graph` 实验开关，其余结构
  结论仍不接管生成；
- 竖隔板本身目前不会单独生成板件（只在门板/开放格交界处补 `见光板`），
  连续层板跨过的是图中画的隔板位置；
- 生成端的侧板固定按 18mm 板厚出板，不还原 CAD 里加宽到 150mm 的收口面板
  （分析端已能识别为同一侧板并比对拼接，v1.54.0）；
- `LoopFinder` 在 SketchUp 自带 Ruby 3.2.2 下曾因容差合并产生零长度原子边、
  吞掉薄面；v1.54.0 起在建边前对顶点索引去重（`indices.uniq!`），已修。

## 性能（v1.52.0）

`LoopFinder` 原来对每条边线性查顶点、对每对线段求交，密集图纸上是 O(S²)。
v1.52.0 改成**均匀网格索引**：

| 环节 | 做法 |
| --- | --- |
| 顶点合并 | 3×3 邻域查询，平均 O(1) |
| T 型交点 | 只查线段包围盒覆盖的网格单元 |
| 线段求交 | 只比较落在同一网格单元的线段对，并跳过平行线 |

实测（纯 Ruby，78 个 DWG 源）：

| 图纸 | 边数 | 闭合面 | 改前 | 改后 |
| --- | --- | --- | --- | --- |
| 单个柜体立面 | 19 | 17 | 0.001s | 0.001s |
| 整图平面图 `国际花城04` | 2919 | 913 | 8.8s | 0.88s |
| 合成 100×100 网格 | 20200 | 10000 | — | 0.76s |

78 个源的闭合面集合与旧实现**逐面完全一致**（SHA256 摘要对比 0 差异），
另有 59 个边界/随机用例（空输入、单线、重复线、零长度、共线重叠、
T 型交点、抖动端点）与旧实现结果一致。

复现（不需要真实图纸）：

```bash
ruby tools/bench_loop_finder.rb          # 20×20 / 50×50 / 100×100
ruby tools/bench_loop_finder.rb 200 200  # 自定义网格
```

交叉验证的 400 条边上限因此改为**语义**门槛（排除整图平面图），不再是性能保护。

## 下一步

1. 用更多真实图纸扩充 Golden Test，覆盖异形、斜线、多列拼接；
2. 把 `BoardAssembly` 接到生成端，处理非通宽线的拼接（现有逻辑只认 `full_width_splits`）；
3. 门扇与开放空间的关联（门扇覆盖了哪个开口、开向）；
4. 逐步接管旧判断，接管前必须跑现有 42 个来源的逐板回归。
