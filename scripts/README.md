# scripts/ — 可运行的 PowerShell 入口

Windows PowerShell 5.1 脚本按职责分组；文件名保持不变。脚本之间通过 `lib\paths.ps1` 的 `Get-BiliScriptPath` 按脚本名定位（旧平铺夹具自动回退）。统一调用形式：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\<路径>.ps1 [参数]
```

## 顶层入口（8 个）

| 脚本 | 用途 |
|---|---|
| `collect.ps1` | 用专用 Edge 配置（CDP）采集观看历史、收藏、关注、动态、合集等 |
| `run-task.ps1` | 调度外壳：单实例锁、超时、重试，把结果写入 `status.json` |
| `tray.ps1` | 托盘图标、菜单、悬浮数据卡、通知 |
| `settings-server.ps1` | 托盘背后的本机回环 HTTP 服务器，提供设置页与只读洞察接口 |
| `setup.ps1` | 首次配置：数据目录、浏览器、备份、托盘自启、快捷方式 |
| `uninstall.ps1` | 卸载辅助：先展示范围，按确认移除计划任务/程序组件；默认不删归档 |
| `query.ps1` | 只读查询归档（观看、收藏、UP、时间范围等） |
| `open-bimpression.ps1` | 单入口：托盘已在运行则打开设置页，否则启动托盘 |

## `ai/` — 给 AI 与分析的读取层（只读优先）

| 脚本 | 用途 |
|---|---|
| `ai-index.ps1` | L0 清单（`bili-ai-index/0.1`）：来源、大小、新鲜度、预设与工具，不含标题 |
| `preset.ps1` | 6 个只读预设：`fav-folder-audit` / `weekly-topics` / `up-profile` / `collection-audit` / `special-follow-seat` / `delayed-revisit` |
| `signals.ps1` | 行为信号 L0–L4 分级（`bili-signals/0.1`） |
| `actions.ps1` | AI 动作入口：`find` / `open` / `play` / `download`（只写 `meta.json`，不内置下载器）/ `log`；调用写 `<DataRoot>\_ai\actions.jsonl` |
| `ai-setup.ps1` | 探测本机播放器（弹弹play / mpv / PotPlayer），写 `<DataRoot>\_ai\players.json` |
| `revisit.ps1` | 延时回看队列、匿名评论快照与对比（`-Mark` / `-List` / `-RunDue`） |
| `eval.ps1` | 离线规则式评测回归（`bili-eval/0.1`），不调用模型、不联网 |

## `ops/` — 运维、备份与自检

| 脚本 | 用途 |
|---|---|
| `backup-cold.ps1` | 冷备份：只复制文本快照到第二块盘（不含封面） |
| `backup-package.ps1` | 打便携归档包（含 `MANIFEST.json`，可校验） |
| `restore.ps1` | 校验备份包并解到一个临时目录 |
| `register-task.ps1` | 按 `config.json → Automation` 注册/移除计划任务 |
| `doctor.ps1` | 只读健康检查：归档是否健康、最近备份是否及时 |
| `selftest.ps1` | 只读安装自检（不联网、不写盘、不改计划任务） |
| `verify-files.ps1` | 按 `SHA256SUMS.txt` 核对发布文件 |
| `check-update.ps1` | 只读检查更新，不下载、不替换 |
| `export.ps1` | 把动态与关注分组导出为可读 Markdown |
| `report.ps1` | 离线报告（不启动浏览器、不联网、不调用 AI） |

## `ui/` — 设置页、分享与 GUI 验证

| 文件 | 用途 |
|---|---|
| `settings.html` / `settings.schema.json` | 本地设置 UI（内含英文词典）与设置项唯一事实源 |
| `share.ps1` | 读 `assets\share\` 模板生成分享卡片 HTML、可粘贴文案与备份包说明 |
| `gui-smoke.ps1` | 托盘冒烟：临时 DataRoot、启动、单实例、干净退出（`tools\regress.ps1 -WithGui` 调用） |
| `gui-uia.ps1` | 导出设置窗口的 UI Automation 树，供结构断言与无障碍检查 |

## `ext/` — 浏览器扩展侧采集与内容归档

| 脚本 | 用途 |
|---|---|
| `fetch.ps1` | 取单个视频的播放地址并下载（WBI 签名；不进发布包） |
| `fetch-media.ps1` | 一次性抓单视频媒体、置顶评论等 |
| `fetch-covers-hd.ps1` | 为收藏下载高清原封面 |
| `archive-articles.ps1` | 本地归档 B站专栏（不进发布包） |
| `watch-ups.ps1` | 只读、匿名、低频追踪关注 UP 的投稿（输出到 `UP动态`） |
| `watch-comments.ps1` | 常驻评论观察：对指定视频按间隔采样最新评论 |
| `content-write.ps1` | 用已有素材填充可选内容层（不进发布包） |
| `drafts.ps1` | 只生成私信回复草稿脚手架，从不写入或发送回复 |

发布包按 `build\build-release.ps1` 的显式白名单取脚本：`ext/` 只带 `drafts.ps1`，`ops/` 不带 `export.ps1`，顶层不带 `open-bimpression.ps1`；`build\build-exe.ps1`、`build\build-release.ps1` 会随包放在 `build\` 下。

## 约定

- **编码**：含中文的 `.ps1` 必须 UTF-8 with BOM；纯 ASCII 可不带 BOM。`tools\check-encoding.ps1` 是门禁。
- **新增脚本**：在 `lib\paths.ps1`（以及 `build\src\AppPaths.cs`，若启动器要直接调用）登记名字→路径；需要随包发布还要加进 `build\build-release.ps1` 白名单。
- 参数与退出码以各脚本头部注释和 `docs\数据契约.md` 为准；GUI 与采集脚本默认只读写 `config.json` 指定的 `DataRoot`。
