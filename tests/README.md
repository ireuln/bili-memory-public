# tests/ — 行为测试与夹具

门禁是 Windows PowerShell 5.1 + 系统自带 Pester 3.4（零依赖）：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run.ps1
```

`run.ps1` 是唯一门禁入口：先把 5.1 的模块路径放回 `PSModulePath` 最前（避免从 PowerShell 7 宿主启动时找不到 `Get-FileHash` 等），再逐个执行 Pester 文件并汇总。退出码 `0` = 全过，`1` = 有失败；找不到 Pester 会 `SKIP` 并退出 0（标准 Windows 自带 3.4）。2026-12-26 的基线：**231 passed / 0 failed / 0 skipped**。

| 文件 | 覆盖面 |
|---|---|
| `lib.tests.ps1` | 基础库：详情记录转换、收藏夹权重计划等 |
| `preset.tests.ps1` | `scripts\ai\preset.ps1` 六个预设：信封、数字、排序、OutFile 防护 |
| `signals.tests.ps1` | 行为信号 L0–L4、互动事件、回放/自动播放噪声、OutFile 防护 |
| `ai-index.tests.ps1` | L0 清单信封、来源计数、不泄露标题、OutFile 安全、确定性 |
| `revisit.tests.ps1` | 延时回看的队列校验、关键词、快照 diff、到期排序与条目状态机 |
| `updyn.tests.ps1` | 按 UP 动态的目标合并与持久化纯函数 |
| `eval.tests.ps1` | `eval.ps1` 离线评分器：归档答案评测、安全、夹具与退出码 |
| `deleted-list.tests.ps1` | 托盘「失效/已删」列表窗口语义 |
| `card.tests.ps1` | 悬浮数据卡重构（无 GUI 的文案与数据投影） |
| `runlock.tests.ps1` | `lib\runlock.ps1` 单实例锁与陈旧锁回收 |
| `kernel.tests.ps1` | 持久化调度内核（`kernel-state.json`、重试/退避/到期） |
| `kernel-health.tests.ps1` | 内核摘要 → 宿主健康投影的纯函数 |
| `kernel-tray-adapter.tests.ps1` | 托盘内核健康适配器 |
| `archive-bridge.tests.ps1` | 本地文件桥接端到端：幂等导入与持久回执 |
| `run-task-lock.integration.ps1` | `run-task.ps1` 与陈旧锁的集成行为 |
| `settings-insights.tests.ps1` | 设置服务只读洞察入口：白名单、空态、快照与回看 |
| `card-smoke.ps1` | 卡片渲染冒烟，非 Pester，手工运行 |

## 约定

- 夹具只写临时目录（`%TEMP%\bili-*` 一类），Describe 结束即清理；不写真实 `DataRoot`、不联网、不打印真实标题。
- 新增 Pester 文件要加进 `run.ps1` 的 `$scripts` 列表，否则不会被门禁执行。
- 测试脚本遵循编码规则：含中文就存 UTF-8 with BOM；无 BOM 的纯 ASCII 测试用 `[char]0x…` 拼中文字符串。
- 完整回归（编码 + PSScriptAnalyzer + selftest + Pester）用 `tools\regress.ps1`；加 `-WithGui` 再跑 `scripts\ui\gui-smoke.ps1`（需要可用桌面会话）。
