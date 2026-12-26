# build/ — 构建、启动器与安装器

构建产物重新生成、不入库（`dist/`、`dist-update/` 由 `.gitignore` 排除）；只有根目录的 `B印象.exe` 与 `B印象-卸载.exe` 作为用户双击的启动器随仓库保存，且是唯一副本。

| 路径 | 用途 |
|---|---|
| `build-exe.ps1` | 用 .NET Framework 4.x 的 `csc.exe` 从 `build\src\*.cs` 编译两个启动器，输出到仓库根（`-OutDir` 仅本地试验，不再维护 `bin\`） |
| `build-release.ps1` | 按显式白名单复制脚本/静态资源/文档，产出 `dist\bili-memory-<版本>\` 与同名 zip；写 `BUILD-INFO.txt` 与 `SHA256SUMS.txt`。`-NoZip` 只出目录，`-ExtensionSource` 指定扩展构建，`-Version` 覆盖版本 |
| `build-installer.ps1` | 先以 `-NoZip` 调 build-release，再把可选扩展拷入 staging，最后用 Inno Setup 6 的 `ISCC.exe` 编译 `build\inno\B印象.iss`，输出 `dist-update\B印象-Setup-<版本>.exe`；`-NoExt` 不打包扩展 |
| `make-icon.ps1` | 生成 `assets\app.ico`（一次性脚本，产物已提交） |
| `inno\B印象.iss` | Inno Setup 6 脚本：每用户安装到 `%LOCALAPPDATA%\B印象`，不触碰 `config.json` 与数据目录；`ChineseSimplified.isl` 为简体中文语言文件 |
| `.psscriptanalyzer.psd1` | 静态分析规则集（`tools\regress.ps1` 使用） |
| `src\` | C# 启动器源码，见下表 |

## `src\` — C# 启动器源码（.NET Framework 4.x，WinForms）

| 文件 | 用途 |
|---|---|
| `Launcher.cs` | `B印象.exe` 入口：对照 `SHA256SUMS.txt` 做完整性检查、首次运行向导、启动托盘或设置窗口 |
| `AppPaths.cs` | 脚本名 → 分组路径映射与安装根定位（以启动器所在目录为根；若缺 `lib\paths.ps1` 则向上一级查找） |
| `SettingsForm.cs` | 设置窗口（功能与设置） |
| `Uninstaller.cs` | `B印象-卸载.exe` 入口 |
| `Theme.cs` | 窗口明/暗配色，与 `lib\card.ps1` 的色板对应 |
| `UiNotice.cs` / `NoticeDialog.cs` | 通知提示音与自绘通知对话框 |

## 打包边界

- 脚本与文档是**显式白名单**：新文件不写进 `build-release.ps1` 的 `$scripts` / `$files` 或 `docs\release-include.txt` 就不会随包发布。
- `lib\`、`tools\`、`assets\` 整目录复制；`tools\shots\` 是本地真实界面截图（已在 `.gitignore`），复制后、生成校验和与压缩前被**显式删除**，永不进入 zip 或安装器。
- 发布包永不包含 `config.json`、`backup-secret.json`、`status.json`、`run.lock`、`.git`、`dist`、`dist-update`、`fetch.ps1`、`archive-articles.ps1`。
- `build-installer.ps1` 的扩展源默认是同级 `git-workspace` 里扩展项目的 `release\bili-impression`，可用 `-ExtensionSource` 或环境变量 `BILI_EXT_SRC` 覆盖；找不到时跳过扩展而不是失败。

## 常用命令（Windows PowerShell 5.1）

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\build\build-exe.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\build\build-release.ps1
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\build\build-installer.ps1
```

发布前在仓库根跑完整门禁：`tools\regress.ps1`（见 `tools\README.md`）、`tools\check-secrets.ps1 -Staged`。安装器与启动器未签名，SmartScreen/杀毒软件可能提示首次运行风险。
