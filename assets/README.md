# assets/ — 随包分发的静态资源

| 路径 | 用途 |
|---|---|
| `app.ico` | 托盘 / 启动器 / 安装器图标（由 `build\make-icon.ps1` 直接生成：紫色圆角底 + 粗体 B，256px PNG-in-ICO） |
| `cover.png` | 根 `README.md` 的封面图 |
| `icon-concept.svg` | 图标概念草图（`docs\主图标设计草案-20261226.md` 引用） |
| `chime-soft.wav` | 托盘提示音（`build\src\UiNotice.cs` 的 soft 模式） |
| `lang/zh-CN.json`、`lang/en-US.json` | 界面语言包：只覆盖显示标签（Tray / Share / Drafts.shareLabel），不翻译数据路径；由 `lib\ui-lang.ps1` 合并，`config.json → UiLanguage` 选择 |
| `share/card.html` | 分享卡片 HTML 模板（占位符由 `scripts\ui\share.ps1` 填充） |
| `share/post.txt`、`share/post.en.txt` | 中文 / 英文可粘贴文案模板 |
| `share/pack-readme.md` | 备份包内说明模板 |

`build\build-release.ps1` 把整个 `assets\` 复制进发布包；`scripts\ui\gui-smoke.ps1` 与 `gui-uia.ps1` 的临时夹具也整体复制它。新增语言或模板不用改打包列表，但调用方要能找到：语言包走 `lib\ui-lang.ps1`，模板走 `scripts\ui\share.ps1`。文件名与占位符是脚本契约，改名要同步调用方。

> `lang/` 与 `share/` 曾位于仓库顶层，第二轮可读性整理后并入本目录；旧路径不再存在。
