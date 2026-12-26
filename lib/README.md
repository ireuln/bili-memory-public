# lib/ — 共享 PowerShell 库

只被 `scripts\` 入口 dot-source 或经 `Get-BiliScriptPath` 调用，不单独运行。以纯 ASCII 为主，Windows PowerShell 5.1 可直接解析。

| 模块 | 职责 |
|---|---|
| `paths.ps1` | `Get-BiliScriptPath`：脚本名 → `scripts\` 分组路径映射；保留旧平铺夹具回退。新增脚本要在这里登记 |
| `app-log.ps1` | GUI 脚本的最小应用日志（级别取 `config.json → LogLevel`） |
| `atomic-file.ps1` | 原子写/替换等持久性辅助，供调度内核与 `run-task.ps1` 使用 |
| `runlock.ps1` | `run-task.ps1` 的单实例锁；识别并接管崩溃遗留的陈旧锁 |
| `kernel.ps1` | 持久化调度内核：调度事实写入 `kernel-state.json`，托盘只是宿主 |
| `kernel-health.ps1` | 纯投影：把内核摘要映射为宿主可读的健康状态（无定时器、进程、UI） |
| `card.ps1` | 托盘悬浮/自动数据卡的 WinForms 绘制（不抢焦点，跟随系统明暗；色板对应 `build\src\Theme.cs`） |
| `heat.ps1` | 热度快照：每视频每天一行 JSONL，用来观察曲线而非只存最新值 |
| `folders.ps1` | 收藏夹权重：按可配置规则给出关注优先级，不硬编码个人夹名 |
| `detail.ps1` | 单视频详情补全（`x/web-interface/view/detail`，公开接口，无需 Cookie） |
| `updyn.ps1` | `collect.ps1 -UpDynamics` 的纯辅助：目标合并与持久化原语（可单测） |
| `revisit.ps1` | 延时回看纯辅助：队列校验、评论词项去噪、快照 diff 与到期排序 |
| `ui-lang.ps1` | `Merge-UiLanguage`：按 `config.json → UiLanguage` 把 `assets\lang\<lang>.json` 合并进显示文案（不翻译数据路径） |

约定：纯函数优先、便于 `tests\` 注入；写盘走 `atomic-file.ps1`；不在这里读取登录态或硬编码个人路径。
