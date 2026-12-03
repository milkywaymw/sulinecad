# AGENTS.md

本文件给 AI 助手 / 协作者看，约定本项目的日常修改方式。详细流程见 [`docs/WORKFLOW.md`](docs/WORKFLOW.md)。

## 仓库角色

- `milkywaymw/sulinecad-private`（私有）= **开发主线**，日常提交都在这里；含 `test.skp`、真实图纸与本机样例。
- `milkywaymw/sulinecad`（公开）= **评审镜像**，给人看源码与文档；每个版本同步一次，不含 `test.skp`、真实 DWG/DXF、案例库与本地路径。
- 本地工作目录：私有 `D:\3\program\sulinecad`，公开副本 `D:\3\program\sulinecad-public`。

## 修改流程

1. 改代码（私有仓库）→ 2. 热更新或重启 SketchUp 验证 → 3. 跑回归测试 → 4. 升 `VERSION` → 5. 提交并推送私有 → 6. 同步到公开镜像并推送。

- 回归测试：
  ```ruby
  load 'D:/plugins/sulinecad/test/test_plugin.rb'
  SulinecadTest.run
  ```
  必须全部 `PASS` 才能提交。
- 推送需要代理：
  ```powershell
  git -c http.proxy=http://127.0.0.1:7890 -c https.proxy=http://127.0.0.1:7890 push origin main
  ```

## 规则纠正闭环

用户给出「源线框 + 纠正后的柜体」后：

1. 在 `test.skp` 放入样本（源线框 `A$Cxxxxxxx.DWG`，理想柜体 `组件#N`）。
2. 在 `test/test_plugin.rb` 的 `CASES` 追加一行。
3. 修改 `lib/cabinet_builder.rb` 把纠正落成规则。
4. 跑测试确认新旧用例全绿。
5. 提交并推送。

约定：每条纠正规则**默认全局应用**；规则从线框特征推导，不写死尺寸；阈值规则要写注释。

## 禁止

- 不提交 `*.skp`。
- 不把本机路径（`D:/myfile/...`）带进公开仓库。
- 不在同一 SketchUp 同时加载公开版和私有版。
- 不在正式工作模型上跑测试（测试会删除所有 `柜体-*` 实例）。
