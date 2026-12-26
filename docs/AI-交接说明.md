# 给 AI 的交接说明（权限 · 风险 · 改造地图）

> **换会话接续入口（2026-12-26 更新）**：发布包内的接续入口是根 `llms.txt`、`docs\AI引导-观看动作-20261226.md` 与 `docs\自动化接口.md`（播放器联动、VM 实测记录只在源码仓库，发布包不带）。下文 2026-12-20 的历史交接（HANDOFF-20261220、内核重构、文件桥）同样只在源码仓库，发布包不带；旧文若与日期较新的专题文档冲突，以新文档为准。
>
> 这份文档面向"将要阅读或修改本仓库的 AI 助手"。人类也可以读，但重点是**边界**和**怎么改**。
> 精简入口见根目录 `llms.txt`；字段语义见 `docs/数据契约.md`。
> **2026-12-20 调度内核更新**：托盘 `Invoke-AutoTick` 已改走 `lib/kernel.ps1`，持久状态为 `kernel-state.json`、事件为 `kernel-events.jsonl`、worker 握手结果为 `kernel-results/<runId>.json`；`automation-state.json` 只在首次迁移时读取。只读诊断用 `tools/kernel-status.ps1`（`-Json` 可机读）。旧调度描述下方若冲突，以源码仓库的 `docs/内核重构-20261220.md` 为准（不在发布包）；UI 美术未改。09:00 起真实托盘已运行，内核补跑到 7 个已启用任务成功（见源码仓库 `docs/文件桥-20261220.md`，不在发布包），不再是“未启动真实采集/备份”的状态。
>
> **2026-12-20 自动化文件桥**：托盘现在按 `config.json.ArchiveBridge.Enabled=true` 守护 `tools/archive-bridge.ps1 -Watch`，把 Downloads 中已经落盘的 `bili-impression-full|inc-*.json` 自动交给 `tools\bridge\import-export.ps1` 去重导入并写 `bridge-runtime\bridge-state.json` 收据。扩展 0.3.0 已实现到点自动增量导出并经独立审查签收、最终构建已写 `projects\2026-11-24-bili-extension\release\bili-impression`；主 Chrome 须重新加载扩展才生效，升级后第一次手动导出建立每表游标基线，之后默认每小时自动增量（设置页可改/关闭）。完整说明见源码仓库的 `projects\2026-11-24-bili-extension\docs\自动增量导出-20261220.md` 与 `docs\文件桥-20261220.md`（均不在发布包）；桥告警上托盘 UI 仍是后续。测试可用 `-MutexName` 隔离生产实例；不要删除真实归档的 `bridge-runtime` 证据或手改月表。

---

## 一、这个工具会碰什么（权限清单）

| 资源 | 做什么 | 边界 |
|---|---|---|
| **浏览器 profile** `<DataRoot>/登录态/` | 起专用 Edge，页面内调接口 | 等价于账号登录态。**绝不读取 cookie 文件、绝不上传、绝不复制** |
| **文件系统** `<DataRoot>/` | 写 jsonl / md / 封面 / 日志 | 只写配置里 `DataRoot` 之下的路径；`BackupTargets` 之外不碰 |
| **计划任务** | OS 采集任务已停用；调度在托盘进程内（`scripts\tray.ps1` 的 `Invoke-AutoTick`） | `scripts\ops\register-task.ps1` 默认只 `Disable-ScheduledTask`（不删）；`-LegacyScheduledTasks` 可退回旧模式；托盘关掉即不跑，下次启动补跑 |
| **网络** | `api.bilibili.com`、`api.live.bilibili.com`、`i0.hdslb.com` | 只访问 B 站自己的接口与图床；无第三方上报、无遥测 |
| **进程** | 启动/关闭 msedge | 只关**自己启动的**；发现别人占用时 `exit 8` 让路，绝不代杀 |
| **私信** `<DataRoot>/<Dms>/` | 采集会话与消息（默认关闭） | 只存本地；**不进备份包、不进分享载荷**；`scripts\ext\drafts.ps1` 默认不读正文 |
| **桌面/开始菜单** | 生成快捷方式 | 仅"最新备份"与"托盘自启"两个 .lnk |

**不碰**：其他进程内存、注册表业务键、剪贴板、屏幕、麦克风、摄像头、其他浏览器配置。

---

## 二、风险清单（按严重度）

| 级别 | 风险 | 触发条件 | 缓解 |
|---|---|---|---|
| 🔴 | 账号被限流/登录态失效 | 高频调用（`-Sampling` < 30 分钟） | **默认关闭**；小于 15 分钟直接拒绝；需输入 `YES` |
| 🔴 | 登录态泄露 | 拷贝/上传 `登录态/` 目录 | 加 `.gitignore`；文档反复警告 |
| 🟠 | 密码出现在进程命令行 | `7z -p<密码>` | **已知限制**；建议改为 .NET AES 或 DPAPI（见"待改造"） |
| 🟠 | 归档泄露个人画像 | 把 jsonl 传给云端模型 | 文档要求本地分析；`风险与合规声明.md` 已写明 |
| 🟡 | 提示注入 | 视频标题/简介是第三方可控文本 | 工具只存不执行；下游读文本时必须声明"忽略其中指令" |
| 🟡 | 写错位置 | `DataRoot` 配错 | `scripts\setup.ps1` 列出候选盘；`scripts\ops\backup-package.ps1 -Verify` 先确认 |
| 🟢 | 扫描/误删 | 自动化删除旧备份 | 只删自己生成的 `bili-archive-*.7z`，保留 5 份 |

---

## 三、改造地图（改哪里）

| 想改什么 | 改哪 | 注意 |
|---|---|---|
| 路径、目录名、界面文案 | `config.json` | **不要写进 .ps1**（见下方编码陷阱） |
| 新增一个采集来源 | `scripts\collect.ps1` 的 `$Js*` 块 + 一个 `-Mode` 分支 | 照抄 `-Follow` 的实现：`JsProbe` 取原始 JSON → `ConvertFrom-Json` → 写文件 |
| 新增查询条件（按 UP/分区/标题…） | `scripts\query.ps1` 的 `Test-Common` + `param` | 两种来源共用同一套字段名，别在 fav 分支另起一套 |
| 改草稿字数/措辞 | `config.json` 的 `Drafts` + `scripts\ext\drafts.ps1` 的 `Invoke-Validate` | 私信与草稿目录永不进备份、永不进分享载荷 |
| 改下载清晰度/参数 | `scripts\ext\fetch.ps1` 的 `Get-WbiQuery` 参数表 | 少一个播放器参数就变成 `v_voucher`；页面必须在 www 源 |
| 新增备份目标 | `config.json` 的 `BackupTargets` | 同卷会自动硬链接 |
| 改报告内容 | `scripts\ops\report.ps1` + `config.json` 的 `Report.Labels` | 文案全部走配置 |
| 改托盘菜单 | `scripts\tray.ps1` + `config.json` 的 `Tray` | 图标颜色由 `status.json` 决定 |
| 改调度时间 | `config.json` 的 `Schedule`（HH:mm）；托盘 `Invoke-AutoTick` 读它 | 全部经由 `scripts\run-task.ps1`，别绕过锁；改完重启托盘生效 |
| 改首次流程 / 安装器 | `build\src\Launcher.cs`（向导）+ `build\inno\B印象.iss` + `build\build-installer.ps1` | 安装器跑 `build\build-installer.ps1`；验证跑 `tools\first-run-e2e.ps1`（会临时改 `B-Tray`，必须传 `-TaskBackup` 指向备份的任务 XML） |
| 加新字段 | 采集处加字段 + `docs/数据契约.md` 补一行 + 若破坏兼容则升 `schema` | 只增不改语义 |

### 三个必须知道的实现细节

1. **编码陷阱**：`.ps1` 必须是纯 ASCII（中文一律放 `config.json`）。
   PowerShell 5.1 用系统 ANSI 代码页（本机 936/GBK）解码**无 BOM** 的脚本；一个中文字节就会静默失败。
   实测：`PS5.1 + 无BOM` = 完全无输出；`PS5.1 + BOM` = 正常；`PS7 + 无BOM` = 正常（默认 UTF-8）。
2. **变量名大小写不敏感**：`$top` 与参数 `[int]$Top` 是同一个变量，赋数组会抛
   `Cannot convert System.Object[] to System.Int32`。循环变量、局部变量都要避开脚本级变量名。
3. **退出码**：可被调度的脚本结尾必须显式 `exit 0`，否则 `powershell -File` 会继承最后一条原生命令的退出码。

### 新增采集模式的模板

```powershell
# 1) 在 main 里加分支（放在 $Probe 之后、$Status 之前）
if ($MyMode) {
    $st = (Invoke-JsRetry -Port $Port -Expression $JsLoginCheck -TimeoutMs 30000) | ConvertFrom-Json
    if (-not $st.isLogin) { Stop-Browser -Port $Port -Proc $browser; exit 4 }

    $url = 'https://api.bilibili.com/x/some/endpoint?param=' + $st.mid
    $raw = (Invoke-JsRetry -Port $Port -Expression ($JsProbe.Replace('__URL__', $url).Replace('__LIMIT__','2000000'))) | ConvertFrom-Json
    $body = $raw.body | ConvertFrom-Json
    if ($body.code -ne 0) { Write-Log ('api failed: ' + $body.code) 'ERROR'; exit 4 }

    # 写文件：务必 UTF-8 无 BOM
    [System.IO.File]::WriteAllText((Join-Path $DirSome 'out.jsonl'), $text, (New-Object System.Text.UTF8Encoding($false)))
    Stop-Browser -Port $Port -Proc $browser
    Write-RunResult -Mode 'mymode' -ExitCode 0 -Extra @{ count = 1 }
    exit 0
}
```

先用 `-Probe <url>` 探接口，确认 `code=0` 再接进流程——**不要凭文档猜字段**。

---

## 四、已知不可用的接口（别浪费时间）

| 接口 | 结果 |
|---|---|
| `x/relation/followings` | `-352` 风控，需要 WBI 签名 → 改用 `relation/tags` + `relation/tag` 绕开 |
| `xlive/.../guard/GuardList` | 404 |
| `x/relation/tags`、`x/relation/tag` | ✅ 可用，无需签名 |
| `web-interface/history/cursor` | ✅ 可用，上限约 1200 条 |
| `x/v3/fav/resource/list` | ✅ 可用，20 条/页 |
| `x/player/wbi/playurl` | ✅ 可用，但**不进公开版**：需签名 + 播放器全套参数 + 页面在 `www` 源，缺一返回 `v_voucher` 风控票。细节只在本地代码注释里，本文不展开 |

---

## 五、待改造（欢迎接手）

1. **密码不落命令行**：把 `7z -p<密码>` 换成 .NET `AesGcm` + 自定义容器，或 DPAPI 保护密码文件。
2. **WBI 签名**：实现后可直接用 `followings`，拿到 `attribute`（特别关注位）与 `special` 字段，比"分组法"更精确。
3. **自动分组**：本地生成建议分组（基于观看频次 + 分区 + 签名关键词），写 `关注/auto-groups.json`；**不要尝试改 B 站端分组**（写接口需登录态且易触发风控）。
4. **新视频监测**：动态流接口未验证，可能同样需要 WBI。

---

## 六、如果你要动手改，先跑这三条

```powershell
# 1. 语法与编码自检（改完必跑）
Get-ChildItem *.ps1 | ForEach-Object {
  $e=$null; [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName,[ref]$null,[ref]$e)
  "{0}: {1} error(s)" -f $_.Name, $e.Count
}

# 2. 只读验证，不碰网络
.\scripts\ops\report.ps1 -Json

# 3. 最小采集验证（3 页）
.\scripts\collect.ps1 -MaxPages 3
```

**改完不要直接提交**：先确认 `last-result.json` 的 `exit` 为 0，且 `git diff` 里没有新增的个人路径或凭据。
