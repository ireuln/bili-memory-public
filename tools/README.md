# tools/ — 维护、诊断与实验脚本

| 文件 | 用途 |
|---|---|
| `regress.ps1` | 一条命令回归：`check-encoding` → `PSScriptAnalyzer` → `selftest -SkipData` → `tests\run.ps1`；`-WithGui` 追加 `scripts\ui\gui-smoke.ps1`，`-SkipAnalyzer` 跳过静态分析。退出码 0/1/2 |
| `check-encoding.ps1` | BOM 规则守卫：含非 ASCII 的 `.ps1` 必须 UTF-8 with BOM，否则 PS 5.1 会按 ANSI/GBK 误读 |
| `check-secrets.ps1` | 发布前敏感模式扫描。`-Staged` 只扫暂存文件（pre-commit 钩子与发布门禁都用它），`-History` 额外扫全部提交历史，`-Quiet` 只留退出码；命中即非 0 |
| `diag-bundle.ps1` | 生成脱敏诊断包：日志、`status.json`、`launcher.log`、`_ai\actions.jsonl`、`_ai\players.json` 等；不收集 `登录态\`、`config.json`、密钥文件 |
| `kernel-status.ps1` | 只读查看持久化托盘内核状态；不启动 worker、不写状态 |
| `first-run-e2e.ps1` | 首次运行/安装向导的端到端模拟；会临时改 `B-Tray` 计划任务，必须用 `-TaskBackup` 指向备份的任务 XML |
| `content-writer-smoke.ps1` | `content-write.ps1` 在临时根上的端到端测试：真实元数据、合成素材，不碰真实归档 |
| `archive-bridge.ps1` + `bridge\import-export.ps1` | 本地文件中转桥：收件箱导出文件 → 幂等导入 → 持久回执；默认跑一遍退出，`-Watch` 常驻 |
| `export-fav-invalid.ps1` | 从托盘收藏总表导出失效收藏的 JSON 清单 |
| `shot-settings.ps1` | 用 headless Edge/Chrome 给设置页截图（输出到 `tools\shots\`，仅本地） |
| `toast-test.ps1` | 验证桌面 PowerShell 进程能弹 Windows toast（需先设 AppUserModelID） |
| `popup-wpf-demo.ps1`、`popup-wpf-fns.ps1`、`patch-tray-wpf.ps1` | 托盘数据卡的 WPF 原型、XAML 外壳与实验补丁；现行实现仍是 `lib\card.ps1` 的 GDI 卡片 |

## 边界

- `tools\shots\` 是本地开发截图（真实观看记录、封面、收藏夹名），已在 `.gitignore` 中排除，**绝不入库**；`build\build-release.ps1` 在生成校验和与压缩前会显式删除发布暂存目录里的 `tools\shots\`，因此 zip 与安装器都不含它。本地截图不要删，由维护者另行处置。
- `tools\` 除 `shots\` 外会整体随发布包复制（含本 README 与 `bridge\`）；`check-secrets.ps1`、`regress.ps1` 等也在包内，方便使用者自检。
- 维护脚本不得把 `config.json`、`登录态\`、备份密码或真实标题写进日志/诊断包；修改诊断类脚本后先跑 `tools\check-secrets.ps1 -Staged`。
