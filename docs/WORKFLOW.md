# 日常修改机制

本文档记录 Sulinecad 的日常开发与修改流程，避免每次重新摸索。

## 1. 仓库角色

| 仓库 / 目录 | 角色 |
| --- | --- |
| `milkywaymw/sulinecad-private`（私有） | **开发主线**：含 `test.skp`、案例库、板件关系编辑器 |
| `milkywaymw/sulinecad`（公开） | **评审镜像**：只放源码与文档，每个版本同步一次 |
| `D:\3\program\sulinecad` | 私有仓库的本地开发目录（当前 `main` 分支） |
| `D:\3\program\sulinecad-public` | 公开仓库的本地副本 |

> 代码在私有仓库主线迭代；发版后把源码同步到公开仓库。
> 同步时不要带 `test.skp`、真实 DWG/DXF、案例库 / 纠正库 / 阈值 / 本机设置与路径。

## 2. 日常修改流程

```
拉取最新 → 改代码 → 热更新/重启验证 → 跑回归测试
        → 升版本号 → 提交 → 推送
```

### 2.1 拉取最新

```powershell
git -C D:\3\program\sulinecad pull
```

### 2.2 改代码

| 改动内容 | 文件 |
| --- | --- |
| 生成规则 | `lib/cabinet_builder.rb` |
| 闭合环识别 | `lib/loop_finder.rb` |
| 命令 / 菜单 / 输入分支 | `sulinecad.rb` |
| 剪贴板读取 | `lib/clipboard_reader.rb` |
| 导入 / 放置 | `lib/cad_paste.rb`、`lib/placement_tool.rb` |
| 设置面板 | `ui/settings_dialog.rb`、`lib/settings.rb` |

### 2.3 生效方式

- **一键热重载（推荐）**：`Sulinecad.reload`，或菜单 `扩展程序 → Sulinecad → 重新加载插件（开发）`。
  会重新加载全部源码（含 `sulinecad.rb` 与 UI），无需重启；菜单 block 按常量名调用模块方法，
  重载后自动指向新实现。注意：会先取消当前正在使用的工具。
- **只改单个 `lib/*.rb`**：可在 SketchUp 控制台 `load` 单个文件：

  ```ruby
  load 'D:/plugins/sulinecad/lib/cabinet_builder.rb'
  ```

- **改菜单项本身**：菜单结构需要重启才会重建；源码逻辑用热重载即可。
- **默认自动热重载（v1.24.0 起）**：每 2 秒检查源码 mtime，文件稳定 1.5 秒后自动重载。
  只在空闲（选择工具）时执行，不会打断放置/绘制操作。可在设置里关掉 `auto_reload`。

> 首次使用热重载菜单需要重启一次 SketchUp 让菜单注册进去；之后改代码不用再重启。

### 2.4 验证

1. 菜单实机操作一遍（从 CAD 粘贴 → 点击放置 → 生成）。
2. 跑回归测试：

   ```ruby
   load 'D:/plugins/sulinecad/test/test_plugin.rb'
   SulinecadTest.run
   ```

3. 全部 `PASS` 才能提交。

> ⚠️ 测试会清理当前模型里所有名字以 `柜体-` 开头的实例。
> 跑测试前确认当前模型不是你的正式工作文件，或先另存备份。

### 2.5 升版本号

在 `sulinecad.rb` 修改 `VERSION`：

- 修 bug / 小调整 → `1.54.0` → `1.54.1`
- 新增功能 → `1.54.1` → `1.55.0`

### 2.6 提交（私有仓库）

```powershell
git -C D:\3\program\sulinecad add <改动文件>
git -C D:\3\program\sulinecad commit -m "fix: 修正某条规则" -m "具体说明"
```

提交信息前缀：

| 前缀 | 用途 |
| --- | --- |
| `feat:` | 新功能 / 新规则 |
| `fix:` | 修 bug |
| `docs:` | 文档 |
| `chore:` | 杂项 |

### 2.7 推送（私有仓库）

```powershell
git -C D:\3\program\sulinecad `
  -c http.proxy=http://127.0.0.1:7890 `
  -c https.proxy=http://127.0.0.1:7890 `
  push origin main
```

### 2.7.1 同步到公开镜像

只复制私有仓库里受版本控制的源码 / 文档，排除 `test.skp`、真实图纸、案例库
（`sulinecad_cases.json` / `sulinecad_corrections.json` / `sulinecad_thresholds.json`）、
`别人的建议.txt` 与公开版自己的 `.gitignore`：

```powershell
git -C D:\3\program\sulinecad-public pull
# 按需把改动文件从私有仓库复制到公开副本，然后：
git -C D:\3\program\sulinecad-public add <改动文件>
git -C D:\3\program\sulinecad-public commit -m "sync: 公开版同步到 x.y.z（一句话说明）"
git -C D:\3\program\sulinecad-public `
  -c http.proxy=http://127.0.0.1:7890 `
  -c https.proxy=http://127.0.0.1:7890 `
  push origin main
```

### 2.8 缓存目录（v1.24.2）

设置面板里的「缓存目录」控制以下文件的落盘位置：

| 文件 | 用途 |
| --- | --- |
| `sulinecad_paste/*.dwg` | 从剪贴板复制出来的稳定 DWG 副本 |
| `sulinecad_correction_*.json` | 导出的纠正报告 |
| `sulinecad_debug.log` | 调试日志 |

- 留空（默认）使用系统临时目录（`Dir.tmpdir`）。
- 支持 `~` 与 `%VAR%` / `$VAR` 环境变量；目录不存在会自动创建，创建失败回退到系统临时目录。
- DWG 与纠正报告各只保留最近 20 份，日志持续追加。
- 修改设置后无需重启：相关代码每次调用都重新读取该设置。

## 3. 规则纠正闭环

这是本项目最核心的迭代方式：**你发现生成结果不对 → 纠正一次 → 沉淀成规则 + 测试**。

### 3.1 你提供什么

- 源线框（CAD 里的原始图形）
- 人工纠正后的正确柜体（在 SketchUp 里改好的组件）

### 3.2 处理步骤

1. **把样本放进 `test.skp`**
   - 源线框组件命名保持 `A$Cxxxxxxx.DWG` 形式
   - 正确柜体命名 `组件#N`
   - 新导入（v1.49 起）会把根定义改名成 CAD 块名并打 `cad_source` 标记；
     `test_plugin` 的 `CASES` 仍按定义名匹配，写之前先看模型里的实际定义名
2. **在 `test/test_plugin.rb` 的 `CASES` 追加一行**

   ```ruby
   ['源线框定义名', '理想柜体定义名', 预期板件数]
   ```

3. **修改 `lib/cabinet_builder.rb`**，把纠正落成规则
4. **跑 `SulinecadTest.run`**，确认新用例和旧用例全部通过
5. **提交**，提交信息写清楚纠正的场景

### 3.3 快速通道：导出纠正报告（v1.23.5）

不想手工描述差异时：

1. 在模型里同时选中 **源线框、插件生成的柜体、人工纠正后的柜体**（三个对象）。
2. 菜单：`扩展程序 → Sulinecad → 导出纠正报告`。
3. 报告自动写入临时目录并**复制到剪贴板**，直接粘贴给 AI 即可分析差异、推断规则。
4. 报告包含：线框线段/闭合环（mm）、两份板件清单、类型化差异（missing / extra / changed）、相关规则代码位置。
5. 两个柜体按 `entityID` 升序判定方向：先创建的为「生成」，后创建的为「纠正」。

### 3.4 落位后输入深度（v1.35.0）

在「闭合线框转柜体 → 自动粘贴 → 鼠标放置」流程中：

- 线框跟随光标移动时**不再需要键入数字**；状态栏提示「点击放置线框，落位后输入柜体深度」。
- 左键点击落位后弹出深度输入框，默认值是**上次确认的深度**（首次用设置里的 `depth_mm`）。
- 确定后按输入深度生成柜体；取消则保留刚放置的线框、不生成，可稍后选中再转。
- 输入值会写入 `last_depth_mm`，下次弹窗继续作为默认值；不修改 `depth_mm` 设置。
- 「从 CAD 粘贴」单独使用时没有自动转柜体回调，不会弹深度框。

### 3.5 约定

- 每发现一条纠正规则，**默认全局应用**，除非明确要求只针对个别情况。
- 规则优先写成「从线框特征推导」，不写死尺寸。
- 阈值类规则（如开放段 180mm）要写注释说明来源。

## 4. 禁止事项

- ❌ 不要提交 `*.skp`（`.gitignore` 已忽略，但注意别 `git add -f`）
- ❌ 不要把私有仓库的本机路径（`D:/myfile/...`）带回公开仓库
- ❌ 不要在同一个 SketchUp 里同时加载公开版和私有版插件
- ❌ 不要跳过回归测试直接推送
- ❌ 不要在正式工作模型上直接跑测试（会删除 `柜体-*` 实例）

## 5. 临时文件

| 目录 / 文件 | 策略 |
| --- | --- |
| `%TEMP%\sulinecad_paste\*.dwg` | 每次粘贴后只保留最近 20 份（v1.23.6 起自动清理） |
| `%TEMP%\sulinecad_correction_*.json` | 每次导出报告后只保留最近 20 份 |
| `%TEMP%\sulinecad_debug.log` | 追加写入，不自动清理 |

## 6. 常见问题

| 现象 | 原因 / 处理 |
| --- | --- |
| 菜单没出现 | 没重启 SketchUp；或加载器路径不对 |
| 改了代码没生效 | 没重启，或 `load` 的不是当前加载的文件 |
| 测试报「未找到测试线框」 | `test.skp` 没放到项目目录，或当前模型不对 |
| 推送超时 | 没走代理，检查 `127.0.0.1:7890` |
| 生成结果偏移/错位 | 先确认线框是否已居中；参考 `docs/DESIGN.md` 坐标约定 |
