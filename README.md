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
- 间距≈板厚的一对局部横线 = 一块横板。
- 薄板只在「上沿有支撑」时生成。

更完整的说明见 [`docs/DESIGN.md`](docs/DESIGN.md)。

## 目录结构

```
sulinecad.rb              入口：注册菜单、加载模块
lib/loop_finder.rb        从边线识别闭合环
lib/cabinet_builder.rb    柜体板件生成规则
lib/settings.rb           默认参数与持久化
lib/clipboard_reader.rb   读取 AutoCAD 剪贴板 DWG
lib/cad_paste.rb          导入、居中、放置流程
lib/placement_tool.rb     鼠标放置工具
lib/debug_log.rb          调试日志
ui/settings_dialog.rb     设置面板
test/test_plugin.rb       回归测试
tools/                    离线分析 / 导入脚本（analyze_correction、import_corrections）
docs/                     设计文档、修改机制、自学习方向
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
