# Changelog

## Unreleased

### 第二轮可读性整理：顶层减层、仓库地图与发布包排除本地截图（2026-12-26 19:05）

- **顶层减层**：删除与根重复的 `bin\`（两份 exe 与根字节相同）；`src\` 的 7 个 C# 文件并入 `build\src\`；`lang\`（zh-CN / en-US）与 `share\`（`card.html`、`post.txt`、`post.en.txt`、`pack-readme.md`）并入 `assets\`。根目录只保留两个启动器、文档与版本/示例配置。
- **启动器与构建**：`build\build-exe.ps1` 默认输出仓库根（`-OutDir` 仅本地试验），不再维护 `bin\` 副本；`build\build-release.ps1` 从根复制启动器；`scripts\setup.ps1` 去掉 `bin\` 回退；`build\src\AppPaths.cs` 更新注释（`InstallRoot()` 逻辑不变）；启动器与卸载器重建。`build\build-installer.ps1` 与 `build\inno\B印象.iss` 无需改动：staging 结构与 `assets\app.ico` 的相对路径未变，安装器改为从修复后的 staging 重新编译。
- **引用同步**：`lib\ui-lang.ps1` 读 `assets\lang\<lang>.json`；`scripts\ui\share.ps1` 的三个模板路径改到 `assets\share\`；`scripts\ui\gui-smoke.ps1` / `gui-uia.ps1` 暂存目录列表去掉 `share`、`lang`；`lib\card.ps1`、`scripts\tray.ps1` 的源码镜像注释改指 `build\src\`；`docs\自动化接口.md`、`docs\AI-交接说明.md`、`docs\功能清单.md` 与 `README.en.md` 同步。`llms.txt`、`inno` 与 `tests\` 经核对无需改动（无旧路径引用）。
- **文档**：根 `README.md` 以「仓库地图」表替代旧源码目录树；`README.en.md` 增加 Repository map；`scripts/`、`lib/`、`assets/`、`build/`、`docs/`、`tests/`、`tools/`、`mcp/` 各加短 `README.md`。原 `docs\README.md` 本地维护索引保留为 `docs\维护索引-本地.md`（未入库），新的 `docs\README.md` 是公开文档索引。
- **隐私修复（发布阻断）**：`build\build-release.ps1` 整目录复制 `tools\` 时把 `.gitignore` 排除的 `tools\shots\`（76 个本地真实界面截图，5,281,433 字节，含真实标题/封面/收藏夹名）带进了发布包；上一轮已发布的 zip 与安装器均含这 76 张截图（旧 zip 189 条目含 `tools\shots\` 76 条；旧安装器隔离解包 191 文件、含 76 张截图）。现改为复制后在发布暂存目录显式删除 `tools\shots\`，再生成 `SHA256SUMS.txt` 与 zip；安装器从同一 staging 编译。公开 git 树与全部历史从未包含 `tools\shots`（`git rev-list --objects --all` 0 命中）。旧资产在覆盖前各被下载 2 次（GitHub API 2026-12-26 18:50 查询），已发生的下载无法撤回；同名资产覆盖后新下载不再含截图。本地 `tools\shots\` 保留未删，由维护者另行处置。
- **验证（Windows PowerShell 5.1）**：`tools\regress.ps1 -WithGui` → check-encoding PASS、PSScriptAnalyzer（pwsh 7）errors=0 / warnings=315、selftest 25、Pester 3.4.0 **231 passed / 0 failed / 0 skipped**、gui-smoke PASS；`tools\check-secrets.ps1 -Staged` CLEAN。zip：120 文件 / 119 条 SHA，干净目录解压后 `scripts\ops\verify-files.ps1` → `OK: 119 file(s) match`，解压内容与 staging 哈希清单 0 差异，无 `tools\shots`，图像/图标仅 9 个（扩展图标 4、docs/demo 3、assets 2）。安装器（未签名）：隔离临时目录静默安装 exit 0，解包 122 文件（含 unins000.exe / unins000.dat），`tools\shots` 不存在、泄漏名 0 命中、安装日志无 shots 提及，除卸载器外的 119 个文件与 staging 哈希 0 差异；卸载后临时目录、卸载键与进程均清理。
- **提交与发布**：按目录拆分 scoped 提交（`refactor(assets)` ×2、`refactor(build)`、`build(launchers)`、`fix(build)`、`docs(readme)`、`build(launchers)` 重建、`docs(changelog)`）；私有 `origin/main` 推送后，公开 `main` 以 merge 保留私有历史并 fast-forward 同步；GitHub Release [v0.1.2-local](https://github.com/ireuln/bili-memory-public/releases/tag/v0.1.2-local) 的 zip 与安装器资产同名覆盖更新。最终 zip 与安装器的大小、SHA-256 记录在 Release 说明与本地 `CURRENT.md`。

### 仓库目录重构：脚本分组、安装根与脚本名映射（2026-12-26 18:15）

- **根目录收敛**：40 个根 `.ps1` 全部移出根目录。`scripts\` 顶层保留 8 个核心入口（`collect.ps1`、`run-task.ps1`、`tray.ps1`、`settings-server.ps1`、`setup.ps1`、`uninstall.ps1`、`query.ps1`、`open-bimpression.ps1`）；`scripts\ai\` 放 `ai-index` / `actions` / `ai-setup` / `preset` / `signals` / `revisit` / `eval`；`scripts\ops\` 放备份恢复、计划任务、体检与报表；`scripts\ui\` 放 `share` / `gui-smoke` / `gui-uia` / `settings.html` / `settings.schema.json`；`scripts\ext\` 放 `fetch*` / `archive-articles` / `watch-*` / `content-write` / `drafts` / `articles.config.json`。构建脚本与 Inno Setup 源进 `build\`（含 `build\inno\`）；`.psscriptanalyzer.psd1` 放 `build\`。
- **统一解析层**：新增 `lib\paths.ps1`，`Get-BiliScriptPath -Name <脚本名> -Root <仓库根>` 是脚本名→分组路径的唯一映射，并保留旧平铺布局回退（隔离测试夹具仍可用）。所有脚本用内联 bootstrap 从 `$PSCommandPath` 向上找 `lib\paths.ps1` 得到仓库根；`$Root` 仍表示仓库/安装根，`config.json`、`version.json`、`lib\`、`assets\`、`docs\` 位置不变。`lib\kernel.ps1` 的默认 runner、`tray.ps1`、`run-task.ps1`、`settings-server.ps1`、`register-task.ps1`、`selftest.ps1`、`open-bimpression.ps1` 等互调均改走映射；`content-write.ps1` 默认 `BiliRoot` 为仓库根。
- **C# 启动器**：新增 `src\AppPaths.cs`（`InstallRoot()` / `Script(root,name)`）；`Launcher.cs`、`SettingsForm.cs`、`Uninstaller.cs` 统一解析安装根与脚本位置。`B印象.exe` 在安装根或 `bin\` 运行都定位到同一根；`build\build-exe.ps1` 默认输出 `bin\` 并同步更新根目录两份 exe。
- **打包与安装器**：`build\build-release.ps1` 按映射复制白名单脚本、`scripts\ui\` 静态资源与 `lib\paths.ps1`，根目录不再输出任何脚本；`build\build-installer.ps1` 调用新的 `build\build-release.ps1` 与 `build\inno\B印象.iss`（相对路径已按 `build\inno\` 层级修正）。
- **测试同步**：`tests\` 中脚本定位改到分组路径（`ai-index` / `signals` / `preset` / `eval` / `tray` / `settings-server` / `run-task` / `gui-smoke` / `gui-uia` 等）；`settings-insights` 夹具按 `scripts\` 树布置。另修两处测试工具健壮性：`tests\preset.tests.ps1` 不再把只读辅助参数命名为自动变量 `$Error`，预期失败子进程的 stderr 不再在 Stop 偏好下中断外层；`tools\regress.ps1` 运行子测试时局部用 `Continue` 合并 stderr，最终仍以子进程退出码与 Pester 计数判定。
- **文档**：`README.md` 新增「源码目录」与调用示例；`README.en.md`、`llms.txt`、`docs\` 用户文档及脚本帮助文本全部改为分组路径；`llms.txt` 明确 `config.json` 在安装根（`B印象.exe` 与 `lib\paths.ps1` 旁）。`CHANGELOG.md` 历史条目的旧路径保留作历史记录。
- **验证**：Windows PowerShell 5.1 下 `tools\regress.ps1 -WithGui` → check-encoding PASS、PSScriptAnalyzer（pwsh 7）errors=0 / warnings=315、selftest `OK: 25 check(s) passed`、Pester 3.4.0 **231 passed / 0 failed**、gui-smoke PASS；`scripts\ui\gui-uia.ps1` 打开设置窗口成功，`bin\` 副本启动亦定位到安装根；`tools\check-secrets.ps1 -Staged` → CLEAN；重建 `dist\bili-memory-0.1.2-local.zip` 6,988,031 字节 / 189 文件 / 188 条 SHA 校验（解压后 `OK: 188 file(s) match`），SHA-256 `eb95ae99…e2b47`；`dist-update\B印象-Setup-0.1.2-local.exe` 7,948,430 字节（未签名），SHA-256 `47209054…f401a`。
- **发布**：私有 `origin/main` 推送 `1e69a29`（refactor: 整理仓库目录结构）与 `2b63a86`（docs: 同步 issue 模板脚本路径）；公开仓库 `ireuln/bili-memory-public` 经分支 `refactor/repo-layout-20261226` → PR #13 → squash `828dc76` 同步，合并后树哈希与私有 `2b63a86` 完全一致；GitHub Release [v0.1.2-local](https://github.com/ireuln/bili-memory-public/releases/tag/v0.1.2-local) 已发布并设为 Latest，上传 zip 与安装器；GitHub 会把中文资产名清洗为 `B.-Setup-…`，远程安装器资产统一用 ASCII 名 `B-Impression-Setup-0.1.2-local.exe`（二进制 SHA-256 不变），重新下载校验两资产摘要一致。
- **未做/限制**：未改真实归档数据；`tools\content-writer-smoke.ps1` 在本机为 50/51，唯一失败是旧断言要求真实 `<DataRoot>\content` 不存在，而当前归档已有 2 个内容层条目（与本次目录重构无关，未删除该目录）；安装器未签名，未在本版重新跑干净 VM 全流程。

### 分发版 0.1.2-local 收尾：AI 动作入口、播放器联动、安装器与干净 VM 实测（2026-12-26 17:00）

- **分发模式**：`config.example.json` 默认 `AllowLogin=false` / `DistributionMode=true`（缺键时本地按 true/false 兼容）；`collect.ps1` 登录门控 exit 3；托盘分发模式隐藏评论监控菜单、禁用扫码登录；`settings-server.ps1` 路由前加 `$distMode` 守卫，`GET /api/config` 的 sections 不含 `watch`/`tools`，`POST /api/tool` 与 `/api/watch*` 返回 HTTP 403 `disabled in distribution mode`。
- **AI 入口**：新增 `ai-index.ps1`（L0 manifest `bili-ai-index/0.1`）、`actions.ps1`（`find`/`open`/`play`/`download`/`log`，写 `_ai\actions.jsonl`、`origin:"ai"`、`-NoLog`）、`ai-setup.ps1`（探测播放器写 `_ai\players.json`）。`actions.ps1 -Action find` 本地失败时 `ok:false` exit 1 并给出 setup 下一步；`play -Player dandanplay` 走 remote API `127.0.0.1:808` 按库 Id 加载。
- **预设/信号/回看/评测**：`preset.ps1` 6 个只读预设（`fav-folder-audit` / `weekly-topics` / `up-profile` / `collection-audit` / `special-follow-seat` / `delayed-revisit`）；`signals.ps1`（`bili-signals/0.1`）；`revisit.ps1`（延时回看队列）；`eval.ps1`（`bili-eval/0.1`，纯离线规则式）。
- **打包**：`build-release.ps1` 白名单 docs + 扩展随包（`扩展\bili-impression`）+ `SHA256SUMS.txt`；`build-installer.ps1` + Inno Setup 生成 `dist-update\B印象-Setup-0.1.2-local.exe`（未签名）；扩展源改为相对仓库路径并支持 `$env:BILI_EXT_SRC`，ISCC 自动探测标准安装路径/PATH；`tools\archive-bridge.ps1` 与 `tools\bridge\import-export.ps1` 的 `-Archive` 默认值改为 `%USERPROFILE%\B站归档`（不再硬编码个人路径）；测试时间戳改写为乘法表达式避免被手机号正则误报。
- **文档**：重写/更新 `README.md`（新增「0.1.2 新增能力」与文档列表）、`README.en.md`（分发版与 AI 入口）、`llms.txt`（参数说明：`ai-index.ps1` 用 `-DataRoot`/`-ConfigFile`，`actions.ps1`/`ai-setup.ps1` 用 `-DataRootOverride`）、`docs\AI引导-观看动作-20261226.md`（可移植、修正 `find` 范围、补齐 `play/download/-NoLog/-Online/ok:false/ai-setup`）、`docs\功能清单.md`、`docs\能力说明.md`、`docs\公开版介绍-20261226.md`、`docs\分发版目标与验收-20261226.md`（§8 勾选 + §11 验收结果）、`docs\发布说明模板-测试状态.md`、`docs\独立测试引导-20261226.md`、`docs\场景功能设想-20261226.md`、`docs\自动化接口.md`、`docs\数据契约.md`、`docs\AI-交接说明.md`。
- **验证**：Windows PowerShell 5.1 下 Pester 3.4.0 `Invoke-Pester tests -PassThru -Quiet` → Passed=229 Failed=0 Total=229；`tools\check-secrets.ps1 -Staged` CLEAN；发布包 `dist\bili-memory-0.1.2-local.zip` 6.65 MB / 188 文件 / 无 `config.json` / 无 `登录态`，`SHA256SUMS.txt` 187 条全部匹配。
- **干净 VM 实测**（VirtualBox 7.2.24，Windows 11 IoT Enterprise LTSC 10.0.26100.1742）：`setup.ps1` 成功；默认 `collect -Login` exit 3；`/api/config` 无 `watch`/`tools`、`/api/tool` 与 `/api/watch*` 403；托盘交互式任务启动并带起 settings-server；临时 `AllowLogin=true` 后用户本人扫码登录成功（`isLogin:true, code:0`），`run-task.ps1 -Mode history -TimeoutMinutes 8 -Yes` → `done: mode=history exit=0 attempts=1`，`C:\bili-archive\观看记录\2026-12.jsonl` 89 行 / 29333 字节，`ai-index.ps1` → history rows=89，`query.ps1 -Limit 2 -Json` → matched=89 returned=2。
- **弹弹play 联动（本机）**：测试库 8 个 B站 下载 mp4 加入弹弹play 库，库匹配 8/8 BV、7/8 标题、8/8 时长；`actions.ps1 -Action play -LocalFile <全路径> -Player dandanplay` 返回 ok:true 并写 `origin:"ai"` 日志。
- **未覆盖/限制**：真人手动点鼠标部署（目前 guestcontrol 自动化 + 用户扫码）；VM 内 fav/关注/动态等更多登录态采集；托盘菜单逐项 UI 点验；投屏；扩展 settings 默认 false（扩展工作树另管）；安装器完整安装/卸载实测；在线搜索兜底曾遇 B站 412；发布包不内置下载器与文章归档脚本。
- **git 预备**：`.gitignore` 追加 `dist/`、`dist-update/`、`docs/vm-login-qr.png`；内部工作文档（HANDOFF、CURRENT、PRODUCT、审查报告、探针报告、多模型评测、VM实测记录、播放器联动方案等）保留本地不进库；产品源码与产品文档 74 个文件已暂存待提交（commit/push 未执行）。

### 评测表述复核：不把「规则完整时模型照做」当可靠性证据（2026-12-26 09:25）

- 用户质疑（m07047/m07053）：「如果是逻辑判断我觉得不会是需要测试必要」「缺口幻觉在完整规则时应该不是你该考虑的吧 你考虑的别的ai出现错误的前提是不是不完整？」复核 `prompts\g1_gap.txt` 规则 3 确已明写「数据中没有/为 null/未实现/未观测的明确说不可得，绝不编造」→ 缺口题 6/6 守住是照规则的预期行为，不作可靠性证据；q01 caveat 漏项因题面未要求，属题面不完整而非模型违规。
- `docs\多模型评测-20261225.md`：§1 目的加定位说明；§4.2 g1 行、§4.3 第 1/2 条、§5 本轮结论改述（「遵守规则 3（预期行为）」）；新增 §8「复核修订：这份评测在测什么、不在测什么」（不在测模型智能/缺口幻觉；只剩通道可用性 + 接口是否让模型做易错活，如数数组下标；建议不扩 15 题/多轮，`eval.ps1` 只作回归工具）。
- 台账：`memory\决策台账.md` 新增 **D304**（纠正，决策状态生效/执行状态已验证）；`memory\经验候选表.md` 列 C-20261226-01（待用户答是否收进 lessons/experiences）。
- 代码未动；全套测试与编码检查不受影响（文档/台账改动）。

### 阶段 6 收尾：eval.ps1 自动跑分 + 设置页只读洞察入口（2026-12-26 04:10）

- T5 第二轮独立复审结论「可交付」（`docs\审查报告-T5延时回看-20261226-第二轮.md`）；残余：真实 7 天条目待 2027-01-02 到期、队列单写者无锁、匿名窗口非全站。
- 新增 `eval.ps1`（schema `bili-eval/0.1`；`-AnswersDir` 默认 `docs\多模型评测-20261225\answers`、`-OutFile`、`-Table`/`-Json`）：纯离线规则式自动跑分，读 28 份回答（26 份切片 + 2 份豆包文件投递）；按题核对关键数字/字段名/缺口口径（不给编造名单=对，给名单=错），结果 **PASS 19 / PARTIAL 8 / FAIL 1**，与人工判定一致；确定性（两次运行同哈希）；OutFile 拒绝写进来源目录。`tests\eval.tests.ps1` 13 条。
- 设置页新增只读「数据洞察」入口 `/open?section=insights`：`settings-server.ps1` 新只读端点（`snapshot`/`revisit` 两类；严格白名单参数、无快照返回空态、拒绝未知 id 与路径穿越），前端 `ui-i18n.js` 加导航项/文案；`tests\settings-insights.tests.ps1` 6 条（页面接线、未知 id/穿越/缺 token 拒绝、夹具 DataRoot 返回 delayed-revisit envelope、夹具目录不被改且无临时残留、服务关闭清理）。
- `ai-index.ps1`：tools 增 `eval`（available、schema bili-eval/0.1、usage 注明 no model calls, no network）；presets 6/6 implemented。`tests\ai-index.tests.ps1` 断言更新（tools 3→4）。
- `tests\run.ps1`：scripts 列表加 `settings-insights.tests.ps1`；新增 PSModulePath 守卫（避免从 PS7 宿主启动 5.1 时模块路径被污染导致 Get-FileHash 不可用）。全套 Pester **231/231** exit 0（约 60s）。
- 未做/边界：其余 10 题未扩全多模型评分；信号 codebook 未独立成文；阶段 7 未开始；不 commit（沿用项目约束）。

### T5 独立审查第一轮修订（2026-12-26 03:52）

- up-reviewer 第一轮（03:48）结论「需修改」：8 项发现（F1 高：快照保存失败被当成功；F2 关键词未去 URL；F3 默认参数 Pages=3/PageDelayMs=900 不符约定；F4 preset summary.rule 文案把 fetch 失败说成 failed；F5 -RunDue 同 dueAt 未按 id tie-break、跨偏移字典序≠时间序；F6 读改写无锁；F7 lib Get-RevisitQueue 语义校验弱；F8 CLI 失败分支无自动化测试）。报告 `docs\审查报告-T5延时回看-20261226-第一轮.md`；独立实物全套 203（报告比作者多 1 条，按实物为准，后作者全套 212 含新增）。
- F1（revisit.ps1 + lib\revisit.ps1）：-Mark 改为先存临时 `$cand`/校验 Save 返回路径非空，任一步失败 catch 里清空 `$snap=$null; $rel=$null; $baselineOk=$false`，baseline 的 snapshotId/commentCount/endReached 不再填假证据；-RunDue 抽成 lib 新函数 `Invoke-RevisitDueEntry`（可注入 -Fetch/-Save/-ReadBaseline；返回 ok/status/item item 并直接改 entry）——Fetch 成功但 Save 抛错或无返回路径 → 返回 `status='pending'`、item.ok=false error 'snapshot capture or save failed: …'、entry 保持 pending、attempts++/lastAttemptAt/lastError 写入、`latest` 不写；抓取失败同样 pending 可重试；baseline.ok 非 true → status='failed' 且不调 Fetch；快照已保存但读取基线/ diff 失败 → status='failed'、latest{ok:false,diff:null,diffError,…file} 留档；仅 diff 成功才 status='done'、latest.ok=true、done++。
- F2（lib\revisit.ps1 Get-RevisitTopTerms）：ASCII 提取前先 `[regex]::Replace($m,'https?://\S+',' ')` 去 URL，再删 `[xxx]` 与抽词；新增回归测试（URL-only 消息无词项；真实词仍计数）。
- F3：revisit.ps1 默认 `[int]$Pages = 2`、`[int]$PageDelayMs = 800`（DelayDays=7、TermsTop=8 不变）；文档 TermsTop 30→8。
- F4：preset.ps1 summary.rule 改为 'pending and dueAt<=now => due (run revisit.ps1 -RunDue); done only when a diff against the mark-time baseline exists; status failed = baseline unusable or diff failed; a failed snapshot fetch or save leaves the entry pending with lastError for a later retry'；preset 测试加断言（旧文案不得出现）。
- F5：lib 新增 `Get-RevisitDueOrder -Entries -NowDto`：仅 pending 且 Parse-RevisitIso dueAt<=now，按解析后的 UTC instant 升序、再 entry id 升序（结果返回索引）；CLI `$dueIdx = @(Get-RevisitDueOrder -Entries $qList -NowDto $nowDto)`；lib 自带 Parse/Format-RevisitIso（此前 Get-RevisitDueOrder 在只 dot-source lib 的测试里找不到函数）。测试：混合 +08/Z 偏移、同瞬间 tie id、done/未来/坏时间被排除 → '2,0,1'。
- F7（lib Get-RevisitQueue）：必须 schema == 'bili-revisit-queue/0.1'（否则 'unsupported or missing schema'）、entries 属性存在且非 null、且 entries 为数组（否则 'entries must be an array'）；测试三条（坏 schema、对象 entries、null entries）。历史 `.tmp\rv-test` 队列与真实 queue.json 都符合。
- F8（tests\revisit.tests.ps1 10→19 条）：新增 due 排序 1 条 + `Invoke-RevisitDueEntry` 注入 IO 6 条（成功 done/newCount；保存失败 pending+latest null；保存返回 null 视为失败；抓取失败不调 Save；baseline.ok=false 不调 Fetch 直接 failed；diff 读取失败 failed 但保留快照证据 latest.ok=false/file）；F2 URL 1 条；F7 三条（含原有 10 条中的整合）；preset.tests 加 rule 断言（51 条不变）。
- 复验（03:52–03:53）：parser 三文件 parseErrors=0；revisit.tests **19/19**；全套 **212/212** exit 0（约 60s）；check-encoding **OK 128** exit 0；真实加速重跑（清理 .tmp\rv-test 后 `-Mark BV1ybxX6WEJK -DelaySeconds 4 -Pages 2 -PageDelayMs 500` → queued 035236-6c69 baseline ok 39 → 等 5s `-RunDue` → due=1 done=1 failed=0 new=0 exit 0，queue latest.file=BV1ybxX6WEJK\20261226-035243-0bc363.json 且快照存在 → `preset.ps1 -Preset delayed-revisit -DataRoot .tmp\rv-test -Now 2026-12-26T03:55:00+08:00 -OutFile .tmp\revisit-accel-report.json` reportsReady=1 partialWindow=true view 5,272,723→5,272,723 Δ0、danmaku 15,931 Δ0、fav 48,811 Δ0）；真实归档队列 `preset.ps1 -Preset delayed-revisit -Table` → total=1 pending=1 scheduled=1 daysUntilDue=7 actions=[wait-until-due]（未提前 -RunDue）；真实归档 queue 未被修改。
- 残余（未改）：F6 读改写无锁（单写者手动 -RunDue 风险有限；自动化前需加锁/版本检查）；匿名窗口非全站、无弹幕/楼中楼/删除事件；真实 7 天条目 2027-01-02 到期；无定时任务/UI。

### `revisit.ps1` 延时回看 + `delayed-revisit` 预设（T5/P4，2026-12-26 03:45）

- 新增 `lib\revisit.ps1`：`Get-RevisitDirName`（Dirs.Revisit 否则码点默认「延时回看」）；`Get-RevisitQueue`/`Save-RevisitQueue`（schema `bili-revisit-queue/0.1`，缺失返回空队列、坏文件抛错；同目录 `.revisit-queue-<guid>.tmp` + `File.Replace/Move` 原子写）；`Get-RevisitTopTerms`（CJK 2-gram + ASCII 词，去掉 `[xxx]` 与 URL、停用字、count≥2，count desc→term asc，Top N）；`Compare-RevisitSnapshot -Baseline -Current -TopNewCount 5`（先 JSON roundtrip 归一两侧：new rpid 数、missingFromWindowCount、高赞新评论 Top5：like desc→ctime desc→rpid asc、keywords added/removed/movers |Δ|≥2 Top8、statsDelta view/danmaku/fav（缺值 null）、partialWindow=任一侧 endReached=false、note 非全站）。
- 新增 `revisit.ps1`（UTF-8 BOM；匿名只读 GET）：`-Mark <BV|URL> [-DelayDays 7|-DelaySeconds N] [-Pages 1-20=2] [-PageDelayMs 800] [-Note text] [-TermsTop 30] [-Now ISO] [-Json]`、`-List`、`-RunDue`；`-DelayDays 0` 默认 7 天（当 DelaySeconds=0 时）；view → nav.wbi_img（匿名 nav code -101 仍取 keys，只校验 img_url/sub_url 存在）→ reply/wbi/main 签名分页（pagination_reply.next_offset / is_end）；写 `<DataRoot>\<RevisitDir>\queue.json` 与 `<bvid>\<snapshotId>.json`（schema `bili-revisit-snapshot/0.1`：schema/snapshotId/bvid/aid/title/takenAt/windowPages/pagesFetched/endReached/commentCount/comments[rpid,uname,ctime,msg,like,rcount]/keywords/stats[view,danmaku,fav,source]/anonymous/note）。
- `-Mark`：基线抓取成功才记 snapshotId/file/commentCount/endReached；失败仍入队 `baseline.ok=false` + error 且 exit 4；`-RunDue`：仅处理 `status=pending && dueAt<=now`（dueAt asc→id），先 attempts++ / lastAttemptAt；`baseline.ok` 非 true → status='failed'、lastError 明示、不抓到期快照、failed++；抓取失败 → failed++ lastError 保留 pending 可重试（快照未写）；抓取成功先存快照再与基线 diff；diff 成功 → latest{ok:true,at,snapshotId,file,commentCount,endReached,diff,diffError:null}、status='done'；diff 失败/基线文件缺失 → latest{ok:false,diff:null,diffError}、status='failed'、failed++（快照留档）；每处理一条即原子写队列；failed>0 exit 4。
- 自审修复：匿名 nav 不再要求 code==0（-101 正常）；内部 `$list` 与 `[switch]$List` 的变量名冲突全部改 `$qList`；Compare 对内存 OrderedDictionary 与磁盘 PSCustomObject 的 stats/keywords 读取不一致（after/delta 曾 null）→ 两侧 JSON roundtrip 归一 + ordered-dict 回归测试；`-TopNew` 参数与局部 `$topNew` 大小写冲突 → 参数 `$TopNewCount`、局部 `$hotNew`。
- `preset.ps1` 新增第 6 个预设 `delayed-revisit`（`Invoke-DelayedRevisit`；param ValidateSet + 新 `-RevisitDir` 默认 Dirs.Revisit 或「延时回看」；文件头注释/用法；OutFile 保护 `<DataRoot>\<RevisitDir>\queue.json` → exit 2；`-Table` 输出 `[delayed-revisit] generatedAt=… total= pending= due= scheduled= done= failed= reportsReady= withNew= dueBvids=` + 每条 `#rank bvid [status] due= daysUntilDue= actions=[…] | title` + `new= window=a->b missingFromWindow= partialWindow= kwAdded= kwRemoved= movers=` + top 新评论 + kw+/kw-/kw~ + stats delta）；只读队列与本地快照、不联网不写；summary/items 字段如 `docs\数据契约-预设-20261225.md` §5；未做 `missing` 项（缺失/失败进 lastError、warnings 与 latest.diffError）。
- `ai-index.ps1`：delayed-revisit → implemented（command 含 `preset.ps1 -Preset delayed-revisit` 与 `revisit.ps1 -Mark <BV> [-DelayDays 7] … -RunDue`；answers 写 new/热评/关键词/热度变化且标注非全站；无 reason）；6/6 预设 implemented。`tests\ai-index.tests.ps1` 相应断言；`tests\run.ps1` 纳入 revisit.tests.ps1。
- 测试：新增 `tests\revisit.tests.ps1` 10 条（目录回退、队列 round-trip 与无残留 tmp、坏队列拒绝、关键词计数/去噪/排序/Top、diff 计数与 Top 顺序、statsDelta/keywords、ordered-dict 回归、partialWindow、清理）；`tests\preset.tests.ps1` 新增 Describe delayed-revisit 5 条 It（夹具 6 条目 e0/e2 到期、e1 未来、e4 failed、e3 done+diff、e6 done 无 diff）；全套 Pester **202/202**、preset 51、编码 OK 128。
- 真实实测：临时 DataRoot `.tmp\rv-test` 真实 BV `BV1ybxX6WEJK`：`-Mark -DelaySeconds 4 -Pages 2 -PageDelayMs 500 -Note accel-smoke` → baseline ok 39 条；等 5s `-RunDue -Pages 2 -PageDelayMs 500` → `revisit run: due=1 done=1 failed=0 / BV1ybxX6WEJK ok=True new=0` exit 0；`preset.ps1 -Preset delayed-revisit -DataRoot .tmp\rv-test -Now 2026-12-26T03:50:00+08:00` → reportsReady 1、partialWindow true、stats view 5,272,721→5,272,721 d=0、danmaku 15,931→15,931 d=0、fav 48,811→48,811 d=0（`.tmp\revisit-accel-report.json`）。真实归档 `-Mark BV1ybxX6WEJK -Note "real 7d revisit"` → id `BV1ybxX6WEJK-20261226-034438-62a0` due 2027-01-02T03:44:38+08:00 baseline ok 59 条；`preset.ps1 -Preset delayed-revisit -Table` → total=1 pending=1 scheduled=1 due=0 daysUntilDue=7（`.tmp\revisit-real-queue.json`）。
- 文档：`docs\数据契约-预设-20261225.md`（§3 行、§5 标题 6/6 + 用法参数 + 新增长段、§6 L0 presets、§9 评论快照行、§10）；`docs\实现任务-预设-20261225.md`（T5 标题已实现 + 实现/验收/残余段、T6 未做）；`docs\长程规划-20261225.md`（状态行、阶段5 表行、阶段5 已做/G5）；CURRENT；本文件。独立审查（up-reviewer）03:46 已发，待回。

### `-UpDynamics` / `special-follow-seat` 第二轮独立复审（T3/P5，2026-12-26 03:36）

- up-reviewer 只读复审结论 **可交付**（六项全部有效处置、真实 seat 68 席独立复算一致、preset 输出与其复算文件逐字节相同、全套 188/188、编码 OK 125）；残余仅低风险：Append 非事务（极端磁盘满半行需手动处理，现已 exit 4 不多计）、collect 失败分支靠静态核对+helper 抛错测试、checkedAt 元数据保守性。报告 `docs\审查报告-T3-P5-20261226-第二轮.md`。

### `-UpDynamics` / `special-follow-seat` 修订（T3/P5 独立审查第一轮，2026-12-26 03:36）

- 独立审查（`docs\审查报告-T3-P5-20261226-第一轮.md`，03:26）结论「需修改」：1 高（持久化写失败被吞）、2 中低（preset 不验快照语义）、3 低（failedCheckSeats 口径）、4 低（-UpDynAll is_special 合并）、5 低（checked_at 采样时机）、6 中低（collect 无自动化测试）。
- collect.ps1 `-UpDynamics` 持久化：
  - 新 `$apiOkU`/`$persistOkU`/`$snapSavedU` 三态；`$upOk++` 只在 API 成功且行落盘且快照写成功时计；新增 `$upApiOk` 计数并在汇总日志输出 `apiOk= ok= error=`（逐 UP 日志加 `apiOk=/persisted=`）。
  - 行追加改用 `Write-UpDynRows`；抛错时 `okU=false`、`errU='archive append failed: ...'`，不计 `$seenDyn`、不 `$upNew++`、清空 last/recent；快照写失败 catch 记 ERROR + `errU`、`$upErr++`，不再写假成功。
  - 中止后剩余 UP 的错误快照写入逐个 `$wroteA`；失败记 ERROR 并 `$abortFailA++`，但仍 `$upErr++`；日志报告 error snapshots written/failed 数。
  - `checked_at` 改为在 delay/cooldown 等待之后、请求之前采样。
  - 目标构建抽出为 `lib\updyn.ps1` 的 `Get-UpDynTargets`：同一 mid 多分组时后续特别关注行可置 `isSpecial=true`；`-UpDynMax` 在合并后切片。
- preset.ps1 `special-follow-seat`：
  - 快照语义校验：`schema == 'bili-up-dynamics/0.1'`、`mid` 匹配、`checked_at` 可解析、`ok` 必须布尔、`ok=true` 时 `last_dynamic_ts` 必须 null 或正整数；任一不合规 → `snapUnreadable`，`observed=false`、`error='per-UP snapshot unreadable or invalid (...)'`、`code=null`、不贡献 snapshot 数据；有档案历史时落 `check-failed`/retry-collect，否则 `unobserved`/collect-dynamics。
  - summary：`failedCheckSeats` = 按 `dynamicState='check-failed'` 计数（含无快照但有档案的席）；新增 `failedSnapshots`（存在但非 ok 的快照数）与 `missingSnapshotSeats` 作为成因分母；`missing.dynamics-errors` 沿用 failedSnapshots。
- 新 `lib\updyn.ps1`（目标合并 + `Write-UpDynRows` + `Write-UpDynSnapshot` 原子写/失败清 tmp 重抛）。新 `tests\updyn.tests.ps1` 7 条（默认只收特别关注并去重、-All 后续 special 行合并、-Max、追加、占位目录失败仍无 tmp）；`tests\run.ps1` 纳入该文件。
- `tests\preset.tests.ps1`：新 Describe `preset.ps1 special-follow-seat snapshot validation`，9 席夹具（错 schema、错 mid、ok 为字符串、checked_at 不可解析、last_dynamic_ts 负/非数字、无快照有档案、失败快照有档案）2 条 It；preset 由 44→46 条。
- 验证：preset 46/46、updyn 7/7、全套 **188/188**（exit 0）；`tools\check-encoding.ps1` OK（125 脚本）；PS5.1 parser collect/preset/lib\updyn parseErrors=0；真实 `special-follow-seat -Now 2026-12-26T03:33:00+08:00 -OutFile .tmp\seat-review.json` exit 0：seats 68 / observed 68 / active 61 / idle 6 / missing 1 / failedCheckSeats 0 / failedSnapshots 0（Eclipssse mid 3546966527052500 missing days 280，与 03:19 一致）。
- 未覆盖残余：collect 的网络分页/封禁冷却/中止状态机仍无 mock 自动化（仅目标合并与持久化原语有测）；真实 68/68 采集未重跑（下一次采集自然验证）。

### 按 UP 动态补抓 + `special-follow-seat` 预设（T3/P5，2026-12-26 03:25；独立审查待回）

- 起因：长程规划阶段 4 —— T3 动态按 UP 补抓 → P5 特别关注席位体检（用户确认动态为主信号）。
- 采集（`collect.ps1 -UpDynamics`，纯 ASCII、PS5.1；只读 GET；新参数 `-UpDynAll`、`-UpDynMax 0`、`-UpDynPages 2`、`-UpDynKeep 30`、`-UpDynDelayMs 2000`、`-UpDynCoolEvery 10`、`-UpDynCoolSec 60`、`-UpDynAbortAfter 3`；`Invoke-JsRetry` 新增 `-PageUrl`）：
  - 目标默认=特别关注（`tag=特别关注` 或 `tagid=-10`，按 mid 去重）；`-UpDynAll` = 全部 186 成员（未跑）；`-UpDynMax>0` 截前 N。与 `-Collections/-CollectionDetails` 同传 exit 2。
  - 每 UP 读 `x/polymer/web-dynamic/v1/feed/space?host_mid=<mid>[&offset=]`；**实测 origin 关键点**：默认 `Invoke-JsRetry` 把页面停在 api.bilibili.com（nav），从该 origin fetch space 返回 `{"code":-352}`（连 928915 也一样）；改用 `-PageUrl $HomeUrl`（页面在 `https://www.bilibili.com/`）后 code 0。UpDynamics 分支显式传 `-PageUrl $HomeUrl`（`Invoke-JsRetry` 默认行为不变）。
  - 成功：写 `动态\按UP\<mid>.json`（schema `bili-up-dynamics/0.1`；`mid/uname/is_special/checked_at/ok/code/message/error/pages_fetched/has_more/fetched_count/last_dynamic_at/last_dynamic_ts/last_dynamic_title/last_dynamic_id/recent_dynamics[≤UpDynKeep]`），并把新条目（按 id 对全部 `动态\*.jsonl` 去重）合并进 `动态\YYYY-MM-DD.jsonl`（与 `-Dynamic` 同行结构：id/type/mid/uname/pub_time/ts/major_type/additional_type/title/url；pub_time 为 +08:00）。快照原子替换（tmp → Replace/Move）。
  - 失败：写 `ok=false` + `code/error` 的 error 快照（不保留旧 snapshot 历史——preset 用合并档案的 last 判 `check-failed`）。被封码 `-412/-799/-509/-352/-101`：非被封 → `blockedRun=0`；被封 → `blockedRun++`，未达中止则 sleep `-UpDynCoolSec`；连续 `-UpDynAbortAfter` 次 → 中止循环，对剩余未尝试 UP 写 `error='not attempted: aborted after ...'` 快照；有 error → exit 4。请求间 `-UpDynDelayMs`；每 attempt `-UpDynCoolEvery` 个后 sleep `-UpDynCoolSec`。
- 预设 `preset.ps1 -Preset special-follow-seat`（第 5 个已实现：`fav-folder-audit/weekly-topics/up-profile/collection-audit/special-follow-seat`；`delayed-revisit` 仍 not-implemented；新增 `-IdleDays 30`、`-MissingDays 90`、`-CandidateDays 30`）：
  - 席位 = members.jsonl 中 `tag=特别关注` 或 `tagid=-10`，按 mid 去重（**修复：一个 mid 可同时在特别关注与其他分组**——游研社 31700507、BB姬Studio 96575424 就在 others 里也出现；`candidates` 必须排除所有席位并按 mid 去重，否则曾误报候选 2 人）。
  - 每席输出 `mid/uname/tag/url/seat/followedAt/followTime/daysSinceFollow/observed/dynamicState/riskLabel/suggestedActions/checkedAt/daysSinceCheck/checkStale/code/error/pagesFetched/hasMore/fetchedCount/lastDynamicAt/daysSinceLastDynamic/lastDynamicTitle/lastDynamicId/lastDynamicSource/archiveDynamicsCount/recentDynamics[]/lastPostAt/daysSinceLastPost/postsTracked/lastPostTitle/lastPostBvid`。
  - `observed` = snapshot 存在且 ok=true；lastTs = max(ok snapshot 的 last_dynamic_ts, 档案中该 mid 的 max ts)；`daysSinceLastDynamic` = floor((Now−last)/86400)，无 → null。`dynamicState`：active（≤IdleDays）/ idle（>IdleDays）/ missing（>MissingDays）/ observed-empty（成功检查但窗口内无动态）/ check-failed（最新检查失败但档案有历史动态）/ unobserved（无成功检查且无档案动态，数据缺口，不计入不活跃）。动作：missing→review-seat；idle→watch；observed-empty→check-more-pages；unobserved→collect-dynamics；check-failed→retry-collect；active→keep。`items` 排序 missing→idle→unobserved→check-failed→observed-empty→active，同组 days 降序再 mid 字符串升序。`vacateCandidates=missing`、`watchList=idle`。
  - `candidates` = 非席位的其他分组 followed 成员中，动态档案有 ≤CandidateDays 的近期动态者（≤Samples 条；无 → `missing.candidates affected 0`）。`summary`（seats/observedSeats/unobservedSeats/activeSeats/idleSeats/missingSeats/observedEmptySeats/vacateCandidates/watchList/failedCheckSeats/missingSnapshotSeats/staleCheckSeats/candidatesActive/candidatesReturned/idleDays/missingDays/candidateDays/dynamicsRows/dynamicsBadLines/membersBadLines/postsTrackedSeats/postsFileExists/rule/sorting）、`missing`（dynamics-snapshots/dynamics-errors/posts/candidates 按需）、`warnings` 6 条+、`dataAsOf`、`provenance`、`denominator`（unit `special-follow-seat`）。风格突变 / 疑似卖号**未计算**（需内容基线）。`-OutFile` 保护 members.jsonl、updates.jsonl、`动态\*.jsonl`、`动态\按UP\*`；`-Table` 摘要行 + Top 行。
- **真实数据**（2026-12-26）：全量采集 03:05:29–03:18:53（806.1s）：`targets=68 attempted=68 ok=68 error=0 newRows=1554`，6 次 60s 冷却，无 WARN/blocked；`动态\按UP\` 68 个快照（无 tmp 残留）；档案 14 个 jsonl 共 1595 行（新增 `2026-12-26.jsonl` 1578 行，distinct mids 68）。`preset.ps1 -Preset special-follow-seat -Now 2026-12-26T03:19:00+08:00 -OutFile .tmp\seat-audit3.json`：exit 0 约 1.2s，224,787 B，SHA256 `E8DB56EECF2EBD4EEFFE3C688694946CA9B50E0E7D5BBB3765B98E10D895CE4F`；seats 68 / observedSeats 68 / unobservedSeats 0 / activeSeats 61 / idleSeats 6 / missingSeats 1 / observedEmptySeats 0 / failedCheckSeats 0 / missingSnapshotSeats 0 / staleCheckSeats 0 / vacateCandidates 1 / watchList 6 / candidatesActive 0 / candidatesReturned 0 / dynamicsRows 1595 / postsTrackedSeats 5 / postsFileExists true；missing: `candidates affected 0`；warnings 6。missing 席：Eclipssse（3546966527052500，280 天，last 2026-03-20T09:59:18+08:00）；idle 6：信息差猎手 85d、wenhao_question 83d、解诂 79d、适应型不良白日梦 66d、鸽登晚上起床 44d、动画魂-Anitama 33d。候补 0：非席位 others 115 个但无任何动态观测（本次只采 68 席；`-UpDynAll` 未跑）— 诚实缺口。
- 测试：`tests\preset.tests.ps1` 新增 `Describe 'preset.ps1 special-follow-seat'` **7 条 It**（夹具：6 席 active/idle/missing/observed-empty/check-failed/unobserved + 同组成员重复席位 5001 不得当候选 + 档案候选 6001、过旧 6002、未关注 9999 + updates.jsonl + 阈值切换 + OutFile 保护 + 缺 members 报错；CJK 标签用 `[char]0x…` 构造，因测试文件 BOM-less，PS5.1 会把字面中文读成 ANSI 乱码）。`tests\ai-index.tests.ps1`：special-follow-seat 改 implemented（presets 仍 6 条）；`ai-index.ps1` 同步。preset 单文件 44/44；全套 179/179（45.3s exit 0）；`tools\check-encoding.ps1` OK 123 脚本；PS5.1 parser collect/preset 0 errors。
- 独立复算：`.tmp\reconcile_seat3.py`（直读 members.jsonl + 动态\*.jsonl + 按UP\*.json 重算，不读预设中间文件）对 `.tmp\seat-audit3.json` **FAILS 0**（68 席 state/days/observed 全一致、排序 0 违例、candidatesActive 0、missing candidates 条目一致、dynamicsRows 1595 一致）。
- 文档：`docs\数据契约-预设-20261225.md` §2/§4/§5/§9/§10；`docs\实现任务-预设-20261225.md` T3 节；`docs\长程规划-20261225.md` 阶段 4；本文件；`CURRENT.md`；`docs\审查报告-T3动态补抓-20261226-*.md`（待生成）。

### 追合集采集 + `collection-audit` 预设（T1b，2026-12-26 02:55；含第一轮独立审查修订）

- 起因：用户确认 P3「合集」=「我追的合集/收藏夹」里的 UP 合集（ugc_season）；只读探针（01:56）确认 `collected/list`、`season/list` 可用，`docs\探针报告-20261226.md`。
- 采集（`collect.ps1`，纯 ASCII、PS5.1；只读 GET，登录态沿用 collector Edge，不打印 cookie）：
  - `-Collections [-CollectedMaxPages 80] [-CollectedDelayMs 800]`：`x/v3/fav/folder/collected/list?up_mid=<self>&pn&ps=20&platform=web` 全量翻页；**完整性闸门**：code0 + 每页成功 + `has_more=false` + API `count` 为可解析的非负整数且等于去重后 fetched 才原子替换 `<DataRoot>\合集\collected.jsonl`（否则旧快照保留、`runs.jsonl` 写 ok=false、exit 4）；行含 26 个列表字段 + `first_seen_at`（保留历史最早）/`last_seen_at`；`runs.jsonl` 追加 run_at/mode/ok/code/pages/fetched/api_count/has_more/new/dropped 等；未登录 exit 3。
  - `-CollectionDetails [-CollectionDetailMax 0] [-CollectionDetailDelayMs 1200] [-CollectionDetailForce]`：对 `collected.jsonl` 中 `type=21` 的条目逐个 `x/space/fav/season/list?season_id=<id>&pn&ps=20` 翻页写 `合集\<season_id>.jsonl`（第 1 行 `kind=season` 含 info/code/observed_at/fetched；其后 `kind=media`）；永久拒绝（如失效合集 -404）写一行 `code=-404` 的 season 记录；网络/瞬态错误不写；18h 内已采的跳过可断点续跑；`-CollectionDetailMax N` **先跳过新鲜文件再数 attempted**，达 N break；**完整性闸门**：声明的 `info.media_count` 必须可解析为非负整数且等于实取 media 行数、且未触发 60 页硬顶，否则该季不写（旧文件保留）、WARN、`failed++`、末尾 exit 4。`-Collections` 与 `-CollectionDetails` 同传 → ERROR + exit 2。
- 预设 `preset.ps1 -Preset collection-audit`（只读、PS5.1、纯 ASCII；信封 `bili-preset/0.1`，`denominator.unit='collection-id'`）：读 `合集\collected.jsonl`（缺 → 报错非零）+ `合集\<id>.jsonl`。每条追合集/收藏夹：`id, kind(ugcSeason/folder), typeLabel, title, upper{mid,name}, mediaCount, mediaFetched, mediaComplete, details{observedAt,code,message,mediaCount,fetched,complete,lastItemAt}, invalid, invalidReasons, invalidByFlag, invalidByDetailRefusal, empty, dormant, daysSinceUpdate, daysSinceLastItem, staleDetail, suggestedActions, …`。`invalid` = `attr` 奇数（bit0）或 `state==1` 或明细 code≠0；`dormant` = 非失效且 mtime>0 且 daysSinceUpdate > StaleDays；明细首行必须 `kind=season` 且 id 对得上（空文件/坏首行/仅 media 行 → `details=null`、`invalidReasons` 含 `detail-unreadable`、只给 `fetch-details`，**不 keep**）；`details fetched ≠ 声明 media_count`（含声明缺失）或 `≠ 列表 mediaCount` → 加 `refetch-details` 且不再给 `keep`。`summary` 含 total/ugcSeasons/folders/invalid/invalidByFlag/invalidByDetailRefusal/dormant/empty/mediaTotal/mediaFetched/detailsAvailable/detailsRefused/detailsMalformed/detailsIncomplete/detailCountMismatch/listVsDetailCountDiff/lastRun*/returned/rule；`missing` 按需出 details / details.refused / details.unreadable / details.incomplete / updatedAt / createdAt；`summary.rule` 写明 id tie-break 是字符串字典序（非数值序）。`-OutFile` 保护整个 `合集` 目录与 config。
- **真实数据**：`collected.jsonl`（02:30 采集）990 条全取（50 页，code 0，has_more=false，type21=985 / type11=5，new 990）；明细首轮爬取（02:31–02:50，旧代码）done=836 / invalidated=145 / skipped=3 / failed=1 / mismatch=0（失败为 season 73927 transient API -503，未写文件）；用修订后代码重跑：`985 season(s) in snapshot … skipped=984 (fresh<18h) done=1 failed=0` exit 0 → 985 个明细文件（840 code0 + 145 拒绝）。`preset.ps1 -Preset collection-audit -Now 2026-12-26T02:52:00+08:00 -OutFile .tmp\col-audit2.json`：exit 0，16.5 s；**total 990 / ugcSeasons 985 / folders 5 / invalid 146（invalidByFlag 146；invalidByDetailRefusal 145）/ dormant 445 / empty 145 / mediaTotal 72,023 / mediaFetched 70,046 / detailsAvailable 840 / detailsRefused 145 / detailsMalformed 0 / detailsIncomplete 0 / detailCountMismatch 0 / listVsDetailCountDiff 7**；missing：details.refused 145、updatedAt 145、createdAt 985。独立 Python 重算（`.tmp\reconcile_col_fixed.py` 直读归档）：**FAILS 0**（valid 840 / refused 145 / fetched 70,046 / mismatch 0 / listdiff 7；排序 prio→days desc→id 字典序一致；7 个 listdiff 条目均含 refetch-details 且无 keep）。
- 独立审查（up-reviewer，02:45，只读）：结论「需修改后交付」——M1 Collections 缺 count 仍可清空旧快照；M2 明细短页/60 页硬顶/声明不符仍写 code0 成功；M3 preset 对空/坏/不完整明细静默 keep；M4 DetailMax 先切片再跳过新鲜文件；L1 id 字符串字典序未声明；L2 collect 分支无自动化测试；L3 同时传两开关无提示；L4 ai-index 对 collection-audit 的描述偏宽（"per-season item lists"）。**处置（02:53）**：M1–M4、L1、L3、L4 均已修（见上）；L2 仅在 `tests\preset.tests.ps1` 增加「flags unreadable or incomplete detail snapshots instead of keeping them」1 条 It（空文件/坏 JSON 首行/仅 media 首行 → fetch-details；声明 3 实取 1 → refetch-details；detail 3 vs list 2 → refetch-details；detailsMalformed 3 / detailsIncomplete 1 / detailCountMismatch 1 / listVsDetailCountDiff 2；missing 两项 affected 3 与 1），collect 网络分支仍无自动化测试。第一轮报告：`.tmp` 内 reviewer 的 TEMP 报告（up-t1b-collection-independent-review-20261226.md）；第二轮待回。
- 第二轮独立复审（up-reviewer，02:55，只读）：结论「需修改（仅中低风险异常数据边界；主流程与当前真实数据可用）」——R1 首行缺 code / 非数字 code 仍被当可读并 keep；R2 declared media_count 缺失时 details.complete 误为 true；R3 collect 详情 JS 把缺失/NaN media_count 归一成 0（应保留 null），分页 $total 直接 [int] 强转；R4 collect 两网络分支仍无自动化测试；R5 collect 注释仍写 count (when present)。报告副本 `docs\审查报告-T1b追合集-20261226-第二轮.md`。**处置（02:58）**：R1 首行 code 必须 `[int]::TryParse` 可解析且 kind=season、id 匹配才算可读，否则 shapeBad → detail-unreadable → fetch-details（不 keep）；R2 `$completeFlag = ($null -ne $dDeclared -and $dDeclared -ge 0 -and $mFetched -eq $dDeclared)`；R3 JS 保留 null（undefined/null/''/非有限/NaN → null）、分页 $total 改 TryParse；R5 注释改写；新增 Pester It「treats a header without parseable code or declared media_count as unusable/incomplete」（901 缺 code、902 code='abc' → fetch-details + detail-unreadable；903 code0 缺 media_count → details.complete=false / mediaComplete=false / refetch-details；detailsMalformed 2、detailsIncomplete 1、detailCountMismatch 1、missing.details.unreadable affected 2）。R4 未做（列已知限制）。第三轮复审（03:00）结论**可交付**（无阻断；唯一残余 R4 低风险测试限制：collect 两网络分支无自动化回归，网络分支结论来自静态 + 真实运行日志，未在线注入异常响应）；复验：`.tmp\col-audit3.json` 与 `.tmp\col-audit2.json` SHA256 完全相同（1,995,913 B），preset 37 It、全套 172/172、编码 OK 121、真实复算一致。三份审查报告均存 `docs\审查报告-T1b追合集-20261226-第一轮.md` / `-第二轮.md` / `-第三轮.md`。
- 验证：`tests\preset.tests.ps1` **37/37**；`tests\run.ps1` 全套 **172/172**（2026-12-26 02:58，46.9 s，exit 0）；`tools\check-encoding.ps1` OK 121 脚本；PS5.1 parser collect/preset parseErrors=0；真实复跑 `.tmp\col-audit3.json` 与 02:52 数字完全一致，独立 Python 复算（`.tmp\reconcile_col_fixed3.py`）FAILS 0；`ai-index.ps1` 中 collection-audit 文案改为 per-collection audit items。
- 文档：`docs\数据契约-预设-20261225.md`（§3/§4/§5 已含 collection-audit 口径与参数）、`docs\数据契约-信号分级-20261225.md`（补齐 signals 契约）、`docs\实现任务-预设-20261225.md` T1b/T3、`docs\长程规划-20261225.md` 阶段 2/4、`docs\README.md`、本文件、`CURRENT.md`。
- 回滚：删 `preset.ps1` 的 `Invoke-CollectionAudit` 与 `collection-audit` 分支/参数、`collect.ps1` 的 `-Collections`/`-CollectionDetails` 分支与参数、`tests\preset.tests.ps1` 的 collection-audit Describe 与新增 It；归档侧 `<DataRoot>\合集\`（collected.jsonl、runs.jsonl、985 个 `<season_id>.jsonl`）为新增快照，可整目录移走回滚（只读来源，不影响 B站端）。
- 已知限制：明细爬取约 19 分钟（985 季 × 约 1.2 s + 翻页）；`listVsDetailCountDiff 7` 是列表快照（02:30）与明细快照（02:31–02:51）时间差造成的计数差，取 refetch-details 建议；不评估合集内容质量、不自动取关、不改 B站端；未排定时任务；未接 UI。

### ① 豆包文件投递补测 + ③ 采集只读探针（2026-12-26 01:57）

- ① 文件投递式读取：豆包桌面（CDP 9225）用 `Input.dispatchDragEvent(files)` 拖入原始 `ai-index.json` + `eval-weekly.json` / `eval-up.json`（prompt 无切片），**2 题 2/2 PASS**：q01 31.6s / 1,011 字符（Top8 全对 + 单账号声明 + 多标签 142 + missing 147/327 + dropped 23/32；keywords 断言核实属实）；q08 22.8s / 608 字符（isSpecial、1227 天、followTime 仅记录、动态 40 天前且稀疏、专栏 453/386/62、看过 5/收藏 57、posts 未追踪）。瑕疵：均超 ≤400 字限制；q01 夹带未标注推断。对比切片版 1 PASS + 4 PARTIAL → 文件投递能读对且更全。存档 `docs\多模型评测-20261225\`（prompts q01_file/q08_file，answers doubao-files__*）；报告加 §7。
- ③ 采集只读探针（`.tmp\mm\probe_t1b*.mjs`，collector Edge 登录态 CDP 9223，已关闭）：T1b `x/v3/fav/folder/collected/list` code 0、count=990、50 页全取（type 21=985/type 11=5、attr≠0=150、media_count=0=145、合计 72,023）；`x/space/fav/season/list` season 9500819 → 26 条与 media_count 一致，失效 9671010 → -404；T3 `web-dynamic/v1/feed/space?host_mid=928915` → code 0、items=12；对照 `wbi/arc/search` → -403。报告 `docs\探针报告-20261226.md`；契约 §9 更新为实测。
- 未做：未落库采集、未改 collect.ps1 / 定时任务；未测 68 人批量动态、评论 T5。回滚：删 `docs\探针报告-20261226.md`、还原 CURRENT/CHANGELOG/契约 §9 与报告 §7 段落。

### T6 评测集跨模型少量测试（2026-12-25 21:46）

- 目的：把 `docs\AI分层读取与评测集-20261225.md` 的题喂给别的模型，验证评测集跨模型可答。5 题（`q01_weekly` / `q05_fav` / `q08_up`（合并原 Q08+Q10）/ `q12_signals` / `g1_gap`）× 5 个模型；prompt = 规则 + L0 精简版（3,968 字符）+ 该题数据切片；要求引用字段路径、null/未实现必须说不可得、≤400 字。
- 通道/模型：ChatGPT 网页免费版（ego Chrome 被 Cloudflare 拦 → 按用户指示用主 Chrome 新窗口 cua 粘贴，3 题）；Gemini 网页（`ask-web.mjs`，q01/q08 抓取串台作废，只 3 题有效）；Kimi K3.1 Pro（moonshot）；GLM-5.3-Flash（siliconflow）；Qwen3.8-27B（siliconflow）；豆包桌面（22:05 拉起 CDP 9225，自写 ask-doubao2 脚本）。ark 的 kimi/glm/doubao 端点未开通。
- 结果：有效作答 **26 份 → PASS 17 / PARTIAL 8 / FAIL 1**。ChatGPT 3/3 PASS；Kimi 4 PASS + 1 FAIL（q01 输出为 11K 字符推理草稿被 max_tokens 截断，未给最终答案）；GLM 3 PASS + 2 PARTIAL（q01 漏「单账号观看≠全网舆情」口径；g1 引 `presets[3]` 应为 `[4]`）；Qwen 4 PASS + 1 PARTIAL（q01 同漏口径；首次超时重试成功）；Gemini 2 PASS + 1 PARTIAL（q05 引 `warnings[8]` 越界）；**豆包桌面 1 PASS + 4 PARTIAL**（22:05 用 `D:\DOUBAO\app\Doubao.exe --remote-debugging-port=9225` 拉起；现成 ask-doubao.mjs 新对话点击误中标题 → 自写 `.tmp\mm\ask-doubao2.mjs`：Esc 关弹框 → Ctrl+Shift+K 新对话 → type/submit → 轮询 receive_message；5 题 13–15 s 全答、数字全对但回答短 150–388 字符：q05 对；q01 漏口径；q08 省 followTime/动态条数标题/listed-failed/posts；q12 只说软标记减半；g1 结论对但引 presets[3]）。缺口题 **6/6** 拒绝编造；核心数字/名字 26/26 正确。
- 发现：丢分主要在「口径限定」和引用索引细节而非数字（q01 数字 4/4 全对）；signals 的判定规则不在信封里，各模型都说「快照未给完整公式」，建议规则文本随 L1 给（codebook）。
- 产物：`docs\多模型评测-20261225.md`；`docs\多模型评测-20261225\prompts\`（5）与 `answers\`（26，含豆包 `doubao__*.txt`）；一次性脚本 `.tmp\mm\`（不入交付）。同步 `docs\AI分层读取与评测集-20261225.md` §3/§4、`CURRENT.md`、`docs\README.md`。
- 已知限制：样本小（5 题、每模型 3–5 题）、单轮、直接给数据切片而非自主工具调用；仍不宣称「AI 友好」。回滚：删上述文档与目录、还原三处文档。

### 新增 `ai-index.ps1`：T6 只读部分第一版（L0 manifest + 评测集）（2026-12-25 19:45；19:57 按独立复核修订）

- 起因：T6「AI 分层读取 + 评测集」只读部分。L0 新增 `ai-index.ps1`（只读、纯 ASCII、PS5.1，schema `bili-ai-index/0.1`）：参数 `-Now/-DataRoot/-HistoryDir/-FavDir/-MasterFile/-FollowDir/-DynamicDir/-WatchUpDir/-WatchDir/-ExportDir/-ConfigFile/-OutFile`。
- 输出：`layer='L0'`、`layers`（L0–L3 路线：L0 manifest → L1 `.summary` → L2 `.items` 投影 → L3 原始行）、`presets`（fav-folder-audit / weekly-topics / up-profile = implemented；delayed-revisit / special-follow-seat = not-implemented + reason）、`tools`（preset / signals / query = available）、`sources`（9 个：history、watch-later、favorites、follows、dynamics、watch-ups、comment-monitor、article-manifests、extension-export）、`missingSources`、`warnings`、`readOnly=true`。
- 只测计数、字节、文件写入时间与脚本文件是否存在；**不含标题/评论/转写，不读登录态/私信**；`rows` 只对 `*.jsonl` 计非空行，非 jsonl（`extension-export`、`article-manifests`）为 null；缺失来源 exists=false 且 rows/bytes/modifiedAt=null。
- `-OutFile`：拒绝任何来源目录（DataRoot 与解析后的 history/fav/follows/dynamics/watch-ups/comments/export 目录，含 `..` 逃出 DataRoot 的配置目录）或等于 config / 自身 / watch-later、master、members、updates、最新导出（exit 2；词法检查不解 junction）；DataRoot 存在但是普通文件 exit 2；同目录临时文件 + 原子替换，UTF-8 无 BOM。
- 实测（`-Now 2026-12-25T19:40:00+08:00`，冷 3.4s / 热 0.6s，9,755 字符 ≈ 2.4K token / 10,026 B）：history 4 文件 10,248 行 / watch-later 133 / favorites 14,407 / follows 186 / dynamics 13 文件 17 行 / watch-ups 160 / comment-monitor 3 文件 329 行 / article-manifests rows null / extension-export `bili-impression-full-20261224-203734.json` 19,800,338 B rows null；missingSources 空。
- 测试：`tests\ai-index.tests.ps1` **16 条**（信封与层表 / 预设与工具可用性 / history 只读月份文件与 modifiedAt +08:00 精确值 / 各来源计数 / extension-export 双 full 按 mtime 取新并忽略 inc / 不泄露夹具里的 TOP SECRET 标题 / warnings 四条精确文案 / 确定性与 KB 级含覆盖后无临时残留 / 缺失来源 / OutFile 三防护 + `..` 逃出被拒 + 同前缀兄弟目录放行 / 空存在目录 / DataRoot 为文件、缺 DataRoot、无效 -Now exit 2 / 末尾清理 TEMP），纳入 `tests\run.ps1` 的 `$required` 与 `$scripts`；全套 Pester **162/162**（37.5s，exit 0）；`tools\check-encoding.ps1` OK **120** 脚本；TEMP 残留 0。
- 评测集 `docs\AI分层读取与评测集-20261225.md`：15 题（Q01–Q12 可评测：weekly 4、fav 4、up-profile 3、signals 2；G1–G3 缺口题：special-follow-seat / delayed-revisit / 追合集）；L0→L1→L2→L3 读取协议与 token 实测（`.summary` weekly 369 / fav 614 / up 275 / signals 411 字符；weekly Top8 投影 957 字符〔keywords 仅投影 `term`；四字段版 454 字符〕；完整信封 40,979 B / 110,438 B / 11,674 B / 25,781 B）；基线抓取 `-Now 2026-12-25T19:45:00+08:00`，输出在 `.tmp\eval-weekly.json` / `eval-fav.json` / `eval-up.json` / `eval-signals.json`（signals 无 `-Now`，`-ExportFile none`）。首轮作者自评 12/12 PASS + 缺口题 3/3 按预期。**独立复核（up-reviewer 19:53）：可交付、无高危；Q01–Q12 数字/名字/引用全部一致**；B 部分 4 处口径写法（Q08 groups 层级、Q10 账面差 5 条/391 条、Q11 6 条并列与 `-ExportFile none` 的含义、Q12 Top8 点不出噪声视频）已改写，A 部分（rows 仅 jsonl、OutFile 保护所有来源目录与单文件、DataRoot 为文件 exit 2、工具 available≠implemented、测试盲点）已修，详见评测集文档 §5。仍不宣称「AI 友好」（缺多模型/多轮问答评测）。
- 文档：契约 §6/§7、评测集文档 §5、实现任务 T6、长程规划状态行与阶段 6、CURRENT、`docs\README.md` 索引。
- 已知限制：`ai-index` 不解析 JSON（rows = 非空行，且只对 `*.jsonl`）；extension-export 只取最新 full 不含 inc；非 jsonl 来源 rows=null；signals 无 `-Now`；归档是活的，评测答案带抓取时间；自动跑分脚本 `eval.ps1` 未写；多模型/多轮问答评测未做；统一入口 5/5 未达成（仅 3/5 预设）。
- 回滚：删 `ai-index.ps1`、`tests\ai-index.tests.ps1`、`docs\AI分层读取与评测集-20261225.md`，从 `tests\run.ps1` 的 `$required` 与 `$scripts` 去掉 ai-index 项，还原上述文档。

### 新增 `preset.ps1 -Preset up-profile`：UP 画像本地足迹版（2026-12-25 13:50）

- 长程规划阶段 3（T4/P2，零采集）：`preset.ps1 -Preset up-profile -Up <mid|BV|UP名> [-Now …] [-Table] [-OutFile …]`。`-Up`：纯数字=mid；`BV[0-9A-Za-z]{10}`=按 bvid 找 owner（watch→favorites→posts，输出 `bvidOwnerSource`）；否则按名字精确再包含（多命中报 `ambiguous` 列表并非零退出；未知名/未知 BV 非零退出）。新增目录参数 `-FollowDir/-DynamicDir/-WatchUpDir/-ExportDir`（默认取 config `Dirs` 的 Follow/Dynamic/WatchUp/Export，ASCII 回退 follows/dynamics/up-updates/export）。`-OutFile` 保护范围扩至 up-profile 全部输入（master、members.jsonl、updates.jsonl、`DynamicDir\*.jsonl`、history 月份文件、ExportDir 下 manifest.json）。
- 输出（`bili-preset/0.1`）：`query`{up,resolvedBy,mid[,bvid,bvidOwnerSource]}；`items[0]`{id,mid,name,followed,isSpecial(关注行 tagid=-10 或 tag=特别关注),groups[],follow{followTime,daysSinceFollow,note}(多组取最早正值),watch,favorites,dynamics,posts,articles}；`summary`{mid,name,followed,isSpecial,groups,watchRows,watchVideos,avgCompletion,partitionsTotal,favRows,favVideos,dynamicsObserved,dynamicsCount,postsTracked,postsCount,articlesSaved}；`watch` 只统计该 UP `author_mid` 的全部月份观看行（video-key 大小写敏感）：rows/videos/firstViewAt/lastViewAt/avgCompletion/completionRows/derivedCompletionRows/completionMissingRows/partitionsTotal/multiTagVideos/untaggedVideos/partitions[{tag,videos,share}]（completion 缺失按 progress/duration 派生并截断 0–1，`completion` 为 0 也算可计算行）；`favorites` 按 `upper_mid`：rows/videos/invalid/lastFavAt/daysSinceLastFav/foldersTotal（rows、invalid 行级，videos 去重键）；`dynamics` 只读 `DynamicDir\*.jsonl`（稀疏，未观测 `observed=false`/`count=null`+`reason`；极端时间戳不用）；`posts` 仅 `config.WatchUps` 追踪者（未追踪 `count=null`+`reason`；追踪但 updates.jsonl 缺失则 `count=null`+reason+`missing.posts`）；`articles` 取 `ExportDir` 下带 `up.mid` 的 manifest.json（多候选按解析后的 generated 时间取最新，未归档 null+reason）。缺源/无数据一律 `null`+`reason` 入 `missing`（members.jsonl 缺失时 `followed/isSpecial/groups/follow` 全为 null）。`dataAsOf` 分来源给最新观察时间（history/fav/follows/dynamics/posts）。
- 实测（`-Now 2026-12-25T13:50:00+08:00`，9.7–9.8s/次）：`-Up 928915` 卢诗翰（特别关注）→ followed=true isSpecial=true groups=[特别关注(-10)] followTime=2023-08-15T22:02:57+08:00 daysSinceFollow=1227；watch rows 5/videos 5 avgCompletion=0（completionRows 1、missing 4）；partitions 财经商业 4 (0.8)、`<empty>` 1 (0.2)；favorites rows 57/videos 57 invalid 0 lastFavAt 2026-09-17 foldersTotal 11；dynamics observed=true count=1 last 2026-11-15；posts tracked=false；articles archived=true listed 453 saved 386 failed 62；missing=[posts]。`-Up 8272905` 黑雪m（仅 WatchUps 追踪）→ followed=false watch rows 20/videos 7 avgCompletion=0.1801 derived 1 favRows 4 favVideos 4 dynamics observed=false posts tracked=true count=6；missing=[follow,dynamics,articles]。`-Up 10330740` 观察者网（未关注未追踪）→ watch rows 0 favRows 42，missing=[follow,watch.avgCompletion,dynamics,posts,articles]。`-Up 卢诗翰`（按名）与 `-Up BV1e2Sxz6EGV`（按 BV→owner 来源 watch）解析成功；`-Up cv54427186` 报未匹配（该 UP 观看行混有 cv 专栏条目）。
- 对账：`.tmp\reconcile_up.py`（156 行独立 Python 只读重算，不复用 preset 代码）对 3 个 UP 各 26 项断言 `diffs=0`。
- 测试：`tests\preset.tests.ps1` 增 7 条 up-profile 夹具用例 + 7 条边界用例（共 **27 条**；含脚注：首跑 18/2 败——dataAsOf.dynamics 期望应为全档案最大 12:00；夹具 bvid 须为 BV+10 位，11 位小写会落入名字分支）；`-ConfigFile` 注入夹具 config（WatchUps: 8272905），不依赖本机配置；全套 `tests\run.ps1` Pester **112/112**（31.2s，exit 0，18:20 复跑；18:59 含 signals 34 条后全套 **146/146**）；`tools\check-encoding.ps1` OK（117 脚本，18:52 起 118 脚本含 signals.tests.ps1）。
- 文档：`docs\数据契约-预设-20261225.md`、`docs\实现任务-预设-20261225.md`、`docs\长程规划-20261225.md`、`CURRENT.md`、本文件。
- 回滚：`preset.ps1` 去掉 `up-profile` 分支与 6 个新参数（`-Up/-FollowDir/-DynamicDir/-WatchUpDir/-ExportDir/-ConfigFile`）/`ConvertTo-IdText`，`tests\preset.tests.ps1` 去掉两个 up-profile Describe 即可；不改动既有脚本/数据。
- 第一轮审查修订（2026-12-25 18:10，up-reviewer 14:07 结论「需修改后交付」；报告 `docs\审查报告-up-profile-20261225.md`）：BV 分支整串锚定 `^BV[0-9A-Za-z]{10}$`（名字含 BV 子串不再误判）；`isSpecial` = tagid -10 **或** tag=特别关注（码点拼接保持纯 ASCII）；members.jsonl 缺失时 `followed/isSpecial/groups/follow` 全 null 且只留 `missing.follows`；tracked UP 但 updates.jsonl 缺失 → `posts.count=null`+reason+`missing.posts`（文件在但该 UP 0 行才为 0）；follow_time 只取 `0<x<=4102444800`（0/负值忽略）；dynamics/posts 极端时间戳截界（不崩溃、不采用假时间；posts 行仍计入 rows）；articles 候选按解析后的 generated 时间取最新（非原串）；favorites rows/invalid 行级、videos 去重键，重复键行给 warning；新增 `-ConfigFile`（测试封闭夹具）。测试 20→26 条、全套 105→111。未做：`-OutFile` junction 别名不做物理路径解析（文档写明词法检查限制）。
- 第二轮复审（2026-12-25 18:18，up-reviewer；报告 `docs\审查报告-up-profile-20261225-第二轮.md`）：结论「**可交付**」（无剩余高/中）。3 个低风险残留于 18:20 修复并补测试：① `posts.created` 解析后按 `<=4102444800` 截界（超界置 null，不采用 2100+ 的假未来）；② dynamics 无可用时间戳被跳过的行 `$badLines++`（warnings 出现 `malformed/skipped json lines`）；③ 相对 `-ConfigFile` 先按 `(Get-Location).Path` 合并再 GetFullPath，`Set-Location` 后不再错位。测试 **27 条**（+相对 ConfigFile）、全套 **112/112**（31.2s，exit 0，18:20；18:59 含 signals 34 条后 146/146）；编码 OK 117→118 脚本。
- 已知限制：UP 动态档案稀疏（仅每 UP 近 7 条、仅 config.WatchUps 与旧 `collect.ps1 -Dynamic` 写入者）；专栏仅覆盖有归档 manifest 的 UP；评论/弹幕内容未纳入；未接 UI/托盘；`-Up` 名字包含匹配对过短名称可能歧义（有多命中列表兜底）；`-OutFile` 路径隔离为词法检查、不解析 junction/符号链接别名。

### 新增只读行为信号层 `signals.ps1` v0.1（2026-12-25 午后）

- 新根目录脚本 `signals.ps1`（只读、纯 ASCII、Windows PowerShell 5.1，schema `bili-signals/0.1`）：读本地观看记录（`观看记录\YYYY-MM.jsonl`）、`稍后观看.jsonl`、`收藏备份\收藏总表.jsonl`，以及扩展全量导出 `bili-impression-full-*.json` 的 `interactions`（like/coin/favorite add|remove）；按 bvid 产出 `grade` L0–L4（L5 预留）、`score`、`vector`（watchDays/effectiveWatchDays/maxCompletion/likedEver/likedNow/coinTotal/favoriteEver/favoriteNow/watchLater/loopSuspected/autoplayNoiseSuspected）。口径见 `signals.ps1` 头部注释；独立契约文档尚未落盘（待补）。
- 实测（最新全量导出 `bili-impression-full-20261224-203734.json`）：videos 20,719；L0 1,078 / L1 3,296 / L2 1,855 / L3 42 / L4 14,448 / L5 0；loopSuspected 0、autoplayNoise 5；liked 120、coin 27、fav 14,407、watchLater 133；耗时 ≈36s（PS5.1）。优化：master/JSON 解析与 Measure-Video 为热点，紧凑记录 + 只对 Top-N 做 ConvertTo-Item；全量排序键预计算无收益。
- 测试（2026-12-25 18:52 补，18:58 按独立审查扩写）：`tests\signals.tests.ps1` **34 条**并纳入 `tests\run.ps1`：9 视频夹具覆盖 L0–L4 分级、跨天有效观看 revisit→L4、like add/remove（likedEver=true/likedNow=false）、coin multiply→coinTotal=2、收藏总表→L4、watch-later→L1、三 session 满播→loopSuspected（watch 分减半）、三次近零→autoplayNoiseSuspected、坏行计数（history rows 10 / nonVideo 1 / badLines 2）、无 export 时互动字段 null+missing、-Table、确定性、UTF-8 无 BOM、-OutFile 防护（DataRoot 内/输入文件 exit 2）；独立审查（up-reviewer 18:57 结论「需修改」，无高）指出 4 个分支盲区与清理缺口后补齐：completion 的 progress/duration 派生（0.5→L2）与不可派生（null→L1）、0.5–0.9 带（0.7→L2 score2）、progress 回落 >15s 触发新会话凑满 loop 与「同距连续观看仅 1 会话不误报 loop」反例、extension favorite add/remove、coin 默认 multiply 与 remove、`-Top 3` 截断（itemsTotal 9/items 3/Table 3 行）、无 export 自动发现（videos 5）、malformed export exit 2、history/export/脚本自身 OutFile 防护（exit 2 + 哈希不变）、末尾 Describe 清理 TEMP 夹具；`tests\run.ps1` 新增 lib/preset/signals 三文件必需检查（缺失 exit 2）；direct `-File` 的 exit code 不是门禁（Pester 3 行为）此点写入测试头注释。此前确无 signals 夹具测试（文档里「signals.tests.ps1 16 条」是误记，已更正）。全套 Pester **146/146**（41.7s，exit 0，18:59）；编码 OK 118 脚本；TEMP 残留 0。第三轮 up-reviewer 19:02 复核结论「**可交付**」（M1–M5 变异全部被杀死：32/2、32/2、32/2、32/2、33/1；报告 `docs\审查报告-signals测试-20261225-第三轮.md`）。真实数据复跑 exit 0。无 UI 接入。
- 回滚：删除 `signals.ps1` 即可，不改既有脚本/数据。

### 新增只读预设层 `preset.ps1`：fav-folder-audit + weekly-topics（2026-12-25 01:30）

- 起因：B印象 产品方向讨论定稿（见 `PRODUCT.md`、`docs\长程规划-20261225.md`），阶段 1 先做数据现成度最高的 P3 收藏夹体检与 P1 本周话题。
- 新增根目录 `preset.ps1`（纯 ASCII、PS 5.1、只读、不联网）：`-Preset fav-folder-audit|weekly-topics`，输出统一信封 `bili-preset/0.1`（schema/preset/generatedAt/window/dataAsOf/denominator/summary/items/missing/warnings/provenance）；`-Table` 可读摘要、`-OutFile` 写 UTF-8 JSON、`-Now` 固定时钟可复现。不写 DataRoot、不读取/打印登录态。
- fav-folder-audit（T1）：23 夹每夹 `videos`（`folders[]` 成员，缺失回退 `folder`，按视频键去重）、`primaryRows`、`invalid`、`invalidTimeKnown/Unknown`、`latestFavAt/daysSinceLatestFav`、`latestInvalidAt/daysSinceLatestInvalid`（仅取 `invalid_known=true` 且日期可解析的失效行，无则 `null`）、`latestInvalidObservedAt/daysSinceLatestInvalidObserved`（所有 invalid 行的 `invalid_since` 首次观察时间，不论可信）、`lowQualityProxy`（`stats_at` 可解析且命中 ≥2 项：duration<30s、play<1000、fav_count/play<0.01；`fav_count` 为 `null` 时该项不评估；仅提示非结论）、`qualityProxyCounts`、`stale`（≥180 天无新收藏）、`suggestedActions`、`cleanupSamples`（≤5 条）、`sources`。
- 实测（`-Now 2026-12-25T01:20:00+08:00`）：23 夹、rawRows 14,400、invalid 2,123（行级）/ 2,155（成员）、invalidTimeKnown 4 / unknown 2,119、multiFolderRows 203、memberships 14,610、stale 7 夹、lowQualityProxy 352（行级）/ 355（成员）、statsMissing 3,526。口径修正：`invalid_known` 仅 true 才可信（invalid 行中 false 31、null 2,088、true 4；「未知」= 非 true 共 2,119）；`summary` 的 invalid/lowQualityProxy 为全表去重视频键计数，逐夹为成员键计数；`-OutFile` 不得落在 DataRoot 内或等于任一输入/`config.json`/脚本自身，否则 exit 2；写入为同目录临时文件 + 原子替换。
- weekly-topics（T2）：只读观看月份文件（`^\d{4}-\d{2}\.jsonl$`，排除同目录 `稍后观看.jsonl`）；半开窗口 `[from,to)`，`Nd` 或 `a..b`；按分区（tag，空→`<empty>`）为话题单元；每项 `videos/rawRows/share/prevVideos/deltaVideos/deltaPct/trend/avgCompletion/completionRows/keywords/examples/sources`；趋势遍历当前窗∪前窗的全部分区（前窗有本窗无 → `trend='dropped'`）；`share` = 分区成员视频数 / 窗口去重视频数，同一视频跨多分区时合计可 >1（`summary.multiTagVideos` 披露，不可相加）；`completion` 为空但 progress>0 且 duration>0 时按 progress/duration 派生并截断到 0–1（`summary.derivedCompletionRows` 披露）；视频键大小写敏感（bvid 优先，缺则 `aid:`/`row:`，`denominator.keyFallbackRows`）；`invalid`/`sampled` 类同上；`missing.history.months` 报告窗口内缺月份；关键词=标题 2–5 字 n-gram + ASCII 词按 `count*(len-1)` 打分并去重叠；代表视频按 views→latest→key 排序，带 bvid/url。
- 实测（`-Now 2026-12-25T01:06:00+08:00`，7d：2026-12-18T01:06→2026-12-25T01:06 +08:00）：rawRows 902 / afterDedup 597（上周期 1,055 / 453）、当前 60 分区（并集 88；前窗独有 28 个以 `trend=dropped` 列出，前窗独有视频 40）、multiTagVideos 176（share 合计 1.296，不可相加）、`<empty>` 174（29.15%，down）、日常 127、单机游戏 70、网络游戏 44、科学科普 33、软件应用 31、人文历史 22、小剧场 22；completion 覆盖 69.73%，keyFallbackRows 6，derivedCompletionRows 0（7d 无缺失可派生行；`missing.completion` 273 行不可派生；全历史 1,201 行缺 completion 中 736 行可按 progress/duration 兜底）。
- 独立审查（2026-12-25 01:40，preset-reviewer；结论「需修改后交付」）后修订：`latestInvalidAt` 不再混入 unknown（另设 observed 字段）；`-OutFile` 路径隔离 + 原子写（同目录临时文件 + `File.Replace`/`Move`）；share 重叠披露；completion 兜底；`fav_count` 为 null 不计低质比；大小写敏感键表（`Dictionary[Ordinal]`）；行级/成员计数按去重键；趋势含 dropped；缺月份上报；坏日期容错（不再抛异常）；`fav_time` 缺失单独报 `missing.favTime` 且不把夹标成 stale；参数校验（`Top 1–50`、`Examples 1–20`、`Samples 1–50`、`StaleDays 1–3650`；`-Json` 保留为兼容空开关，默认即 JSON）；`denominator.unit='video-key'` + `keyRule` + `keyFallbackRows`、`items[].sources`、`dataAsOf.heat`、`summary` 增 active/dropped/multiTag/derivedCompletion/missingMonths/favTimeMissingRows。
- 测试：新增 `tests\preset.tests.ps1`（**13 条**，临时夹具在 `%TEMP%`，覆盖 envelope、行级 vs 成员对账、逐夹失效与 lq、筛选、确定性、半开边界、前窗趋势、关键词、示例 url、缺失计数、重复 bvid、fav_count null、多 tag 重叠、unknown 失效 latestInvalidAt=null、日期边界与坏日期、completion 兜底、dropped 分区、缺月份、OutFile 安全（DataRoot 内/覆盖输入被拒且源文件哈希不变）、参数越界），已纳入 `tests\run.ps1`；全套 Pester **98/98**；`tools\check-encoding.ps1` 115 脚本 OK；固定 `-Now` 两次输出哈希一致。
- 文档：`PRODUCT.md`、`CURRENT.md`、`docs\数据契约-预设-20261225.md`、`docs\实现任务-预设-20261225.md`、`docs\长程规划-20261225.md`。
- 回滚：删除 `preset.ps1`、`tests\preset.tests.ps1` 与 `tests\run.ps1` 中对应项即可；不改动既有脚本/数据。
- 已知限制：话题为规则聚类（分区+标题 n-gram），不是语义话题；关键词可含片段噪声；`weekly-topics` 读全量月份文件线性扫描（约 4–5 s / 10k 行）；未接 UI/托盘；T1b 追合集、T3 动态补抓未开始。

### 失效收藏页按「发现时间」显示最近检出（2026-12-24 20:47）

- 用户反馈托盘失效收藏页「感觉没有更新」（截图：1 个月内 1 条 + 2119 条时间未知）。实查收藏总表（`<DataRoot>\收藏备份\收藏总表.jsonl`，14,400 行，mtime 2026-12-24 04:51:09）：invalid=true 共 **2123** 条；其中 `invalid_known=true` 仅 **4** 条，`invalid_known=false` 31 条，其余无该字段（均按未知）→ 页面只把 4 条可靠时间算进时间窗，所以 1 个月只剩 1 条（2026-12-01 04:50 那个视频）。实际情况：**2026-12-24 04:20 favq 新检出 5 条 + 新增即失效 1 条 = 6 条**，`invalid_since=2026-12-24 04:20:09`；近 30 天记录 24 条、近 7 天 10 条、全部 2123 条。这些 `invalid_known=false` 的当日检出被旧 `Get-DeletedItems` 的 `if (-not $known) { if (-not $isAll) { continue } }` 排除，只藏在「全部」里。另外 `renderDeleted` 首屏标题/计数在 `await loadDeleted` 之前生成，深链首次打开会显示「0 条」而列表有 24 条。
- 修复 `settings-server.ps1::Get-DeletedItems`：时间窗（Days>0）按 `invalid_since`（采集器首次记录失效/检出时间）筛**所有** invalid 行，不再以 `invalid_known` 决定是否进窗；`unknown` 改为「窗内 included 且 invalid_known≠true」的条数；无 `invalid_since` 的记录只在全部显示；`invalid_known` 只作为 `known` 字段给前端显示「约失效」（距上次健康 ≤48h 的近似）或「发现于…时间未知」，不改变是否入选。
- 修复 `settings.html`：时间范围/标题由「失效」改「发现」——`1个月内发现 N 条，其中 X 条实际失效时间未知`；默认排序按 `invalidSince` 倒序（不再 known 优先，避免旧可靠记录压过今日新检出）；行标签 `known ? '约失效 …' : '发现于 … · 时间未知'`；概览 KPI/说明同步改成「发现失效 · 范围」并解释 48h 口径；补 I18N；`renderDeleted` 改为 `buildHead()` 在首个 `await loadDeleted` 之后重建标题计数（并防止 await 期间切走 section 后覆写页面）。
- 验证（2026-12-24 20:45–20:47）：设置服务已由旧 pid 26672 重启为 **pid 16880**（parent 13764，端口 47650，`/ping` 200）；`/api/deleted` 实测 `30d: total=24 unknown=23`、`7d: 10/10`、`all: 2123/2119`。隔离 Chromium 打开 `/open?section=deleted`：页面标题「失效收藏（1个月内发现 24 条，其中 23 条实际失效时间未知）」、列表头「1 个月内发现 24 条」、排序「按发现时间（新→旧）」、前 6 条均为 `发现于 2026-12-24 04:20 · 时间未知`，随后 12-21、12-20 等；无 `.err`；截图 `.tmp\tray-settings-deleted-recent.png`。`settings.html` 内联脚本 `node --check` exit 0；PS 解析 0 错；新增 `tests\deleted-list.tests.ps1`（6 条：窗内未知也纳入、known 标记保留、宽窗同样按记录时间、无时间戳仅全部、不纳入有效行、HTML 排序与 header 重建守卫），`tests\run.ps1` 全套 **Pester 85/85 passed**。
- 2026-12-24 04:20 新检出 6 条（`发现于` 均 04:20:09，实际下架时间未知，全部 `invalid_known=false`）：`BV1AuWj6yEuD` 已失效视频（事件后续追踪/友情收藏5，本次首次见到即失效）、`BV169pk61EJ3` 10月14日劲爆消息！动员全民社保，连锁反应来了（军武司令猿/友情收藏5）、`BV1H6hG6pEHJ` [中配]WARDOGS全面指南：核心机制与玩法解析（环球游戏摸鱼社/友情收藏5）、`BV1LVDSBxEAi` “人们，我们”（Pal_Ronble/友情收藏5）、`BV1vyBGBsEjt` 满清畜生跟世界各国的奴隶贸易！国际猪仔：中国人！（电哥国际论/友情收藏5）、`BV1FC4y1o7KP` 灵梦的大蝴蝶结好好玩啊哈哈(●°u°●)（白浪研/友情收藏3）。其余近 7 天：12-21 中国为什么盛行社会达尔文主义？（东方鸿/系列节目2）、12-21 二战前美国亲纳粹分子在麦迪逊花园广场集会的影像（释明空毛拉/收藏）、12-20 听听小天城喊指挥官❤️❤️❤️（小澪酱cc/同人）、12-20 【少女前线2】羽中给与人形们的…（chord空/现代派抽象）。
- 限制：`invalid_since` 是采集器首次标记失效的时间（对 48h 内两次采集间消失的才近似真实下架时间；本次 6 条上次健康记录多为 2026-10-27，故只是「发现时间」）；扩展弹窗 0.5.3 读的是扩展本地 favs 库，不直接读托盘总表，若要在弹窗看到这 6 条需由托盘「导出失效档案（给扩展）」后在扩展设置页导入（本次未导入主 Chrome）。回滚：恢复本次 settings-server.ps1 Get-DeletedItems 过滤段与 settings.html 相应文案/排序/`buildHead`，重启设置服务。

### 托盘悬浮卡重构：单一 WPF 实现 + 手动/悬停/自动三模式分离（2026-12-24 13:35）

- 起因（用户 2026-12-24 13:16：「优先修 或者重构吧」）：托盘「数据速览」悬浮卡问题多——400×222 在 100% 缩放下裁掉底部 `NextText` 与 `RotText`；旧实现是 `tray.ps1` 内联的 WPF + GDI 双版本（约 600–1487 行），各自维护 pin/自动关闭/计时器/关闭清理，容易漂移和竞态。
- `lib\card.ps1`（新，UTF-8 BOM）：悬浮卡唯一实现。`BiliCardForm : Form` 重写 `ShowWithoutActivation` + `WS_EX_NOACTIVATE`（`0x08000000`）/`WS_EX_TOOLWINDOW`；`Show-DataPopup [-Auto] [-Hover]` 按模式单入口：`-Auto`（任务开始自动弹，只读不抢焦点，任何卡已开时忽略）、`-Hover`（悬停 400 ms 只读卡，任何卡已开时忽略）、无参手动（交互，已是 manual 时点击/双击切换关闭，hover/auto 开着时替换为 manual）。旧的 `Show-DataPopupGdi` 备用实现删除，失败写日志，不再静默切换第二套 UI。
- 布局与生命周期：`Get-PopupHeight` 基数 **222→246**（实测 400×246 完整显示标题/状态带/统计/上次/下次/轮播行），2 个并行任务 284、3 个 322（上限 3 条 band）；`Set-CardLayout` 重建圆角 Region、保持底边锚定并夹在工作区内；`Update-PopupView` 每次 tick 用同一快照刷新状态带/统计/页脚，避免状态带与统计数字来自不同时刻；手动/悬停卡在任务结束后更新一次并停止 job timer，但保持打开，下一次任务开始由托盘重新启动 timer；自动卡任务结束（或打开时任务已结束）4 s 后关闭；关闭/FormClosed 释放 job timer、轮播 timer、Region、cardMode 等状态。打开失败也清理半成品与计时器。
- `tray.ps1`（UTF-8 BOM）：只剩 dot-source `lib\card.ps1` + 托盘菜单/悬停/自动入口接线；`hoverTimer` 只管理 `cardMode='hover'`（菜单打开/按键按下不弹卡；离开卡或图标 700 ms 后关悬停卡；manual/auto 不受悬停逻辑影响）；菜单退出/context 打开时 `Close-BiliCard`。
- 两处健壮性补强：① `Update-Tray` 只要看到 running 且卡存在就 `Start-PopupTimer`（不再只在 running 状态跳变时启动，防手动卡在任务更替间隙停在旧数据）；② job timer 判定 running 时用 `$script:runAlive -ne $false` 约束 `status.json` 的 running 戳，防 wrapper 已死但 status 仍写 running 时自动卡永不关闭。③ `Invoke-AutoTick` 在 PreviewMode 下直接 return，`-PopupPreview` / `-PreviewSeconds` 只预览卡片，不碰调度器/kernel/桥/设置服务。
- 测试：新增 `tests\card.tests.ps1`（9 条纯/静态断言：两文件语法 0 错、BOM、单一 WPF 实现、三模式入口、高度 246/284/322、模式标签/时间格式、timer 释放、running 状态重新 arm、PreviewMode 只读）并接入 `tests\run.ps1`；新增 `tests\card-smoke.ps1`（手动 STA 交互冒烟：真 WinForms/WPF 卡、样式位、模式互斥/替换、自动生命周期、1↔2 任务伸缩、底边锚定、4 s grace、陈旧 status 防护、计时器释放，`-Scenario logic` 最近实测 40–41 断言 0 失败；`-Scenario show -Mode ... -Shot ...` 可截图）。`tests\run.ps1`：**Pester 3.4.0 passed 79 / failed 0 / skipped 0**。
- 真实托盘隔离预览：`.tmp\tray-preview-shot.ps1` 仅复制必要文件到 `.tmp\tray-smoke` 并把 Mutex 名改为 Preview（不动运行中的 pid 6432），以 `-PopupPreview -PreviewSeconds 6` 跑真实 `tray.ps1`：成功找到并截取 400×246 卡片 `.tmp\tray-preview-real.png`（13:33 本地数据：今天新增 22 / 近7天 815 / 本月 4004，标题/状态/上次/下次/轮播全部可见）；预览进程在 PreviewSeconds 到期后退出（已确认该 PID 不存在），无 stderr；原托盘与服务仍在。
- 当前生效：运行中的托盘 pid **6432** 仍是旧内存代码，需退出重开（右键托盘 → 退出，再启动）才加载新实现；设置服务 pid 31880 / 47650 不需改。回滚：`.tmp\tray.ps1.bak-20261224-cardrefactor` 覆盖回 `tray.ps1`，删除 `lib\card.ps1`（或留用不 dot-source），重启托盘。
- 已知限制：像素高度按 100% 缩放实测，其他缩放比/超长字体未验证；`Deactivate` 点击外部关闭依赖 dummy 窗口能否在前台激活（STA 冒烟某些轮次因桌面焦点不可抢而跳过该项，另有一轮实测通过）；`ElementHost` 中 WPF 文本点击是否触发 WinForms Deactivate 未做真人级鼠标验证；本轮未动运行中原托盘，故用户端「悬停/单击/双击」手感需重启后人工确认。

### 设置页新增「诊断与报告」：只读工具按钮化（2026-12-24 12:47）

- 用户「继续？」后按功能可达性清单 P1 首批落地：托盘已有只读工具从命令行搬进设置页，不用再问助手或开终端。
- `settings.html`：导航新增 `tools`「诊断与报告」（图标 `⚒`，自定义页）；`renderTools` / `runTrayTool` 提供四个按钮：**系统体检（doctor）**、**生成离线报告（Top 25）**、**导出失效档案（给扩展）**、**打开扩展的导入页**（调用已有 `openExtensionPage('import')`）。点击后按钮禁用、`#toolout` 显示命令原文与 `— exit N —`；`pageIndex` 加搜索入口；输出框用主题变量（深/浅色均可读）。
- `settings-server.ps1`：新增鉴权 `POST /api/tool`（body `{name}`，白名单 `doctor` / `report` / `export-invalid`；未知 400，脚本缺失返回 `{ok:false,error:"script not found"}`）；`Invoke-ToolScript` 用隐藏子 PowerShell 执行并把 stdout/stderr/退出码以 JSON 返回。实现注意：Windows PowerShell 5.1 的 `Start-Process` 在环境块同时存在 `HTTPS_PROXY`/`https_proxy` 时抛「字典中的关键字已添加」，因此经 `cmd.exe /d /s /c` 重定向到临时文件、再用 `System.Diagnostics.Process` 等待，超时 300 s；输出按严格 UTF-8 解码，失败回退系统 ANSI（中文路径正常）。外层 `catch` 现在把异常写入 `%TEMP%\bili-settings-server-error.log`，便于下次排障。
- `settings.schema.json`：新增 `{id:"tools", title:"诊断与报告", type:"tools"}` 段。
- 验证（2026-12-24 12:35–12:47）：PS 解析 0 错、schema JSON OK、设置页内联脚本 `node --check` OK；`POST /api/tool` 实测 `doctor` 109.2 s exit 0（23 ok / 2 warn / 0 error）、`report` 16.2 s exit 0（生成 `<DataRoot>\报告\report-20261224-1243.md`）、`export-invalid` 2.6 s exit 0（`<DataRoot>\导出\收藏失效-20261224-124254.json`，417,075 bytes）；未知工具 400。无头 Chrome 交互：`#tools` 标题/3 个工具按钮/导入按钮存在，点导出后 4.0 s 输出 `— exit 0 —` 且按钮恢复、0 exception，截图 `.tmp\tray-settings-tools.png`；托盘 Pester 70/70 通过。
- 运行态：设置服务重启为新 pid **31880** / 端口 **47650** / parentPid **6432** / `idleMinutes=0`（旧 18876 已停；托盘仍为旧内存代码，下次重启由 `Ensure-SettingsServer` 接管）；设置页 HTML 每次请求读盘，旧标签刷新即可看到新分区。
- 已知限制：服务是单线程循环，体检/报告运行期间其他设置 API 请求会排队等待（约 2 分钟）；页面按钮禁用防重复点击，但没有跨标签页/跨客户端的并发锁；工具输出原样显示，不做脱敏或结构化渲染；`query` / `restore` 等带参数或写操作的工具尚未按钮化（后续批次）。

### 设置服务改为随托盘常驻（2026-12-23 21:03）

- 用户追问：在托盘点对扩展联动模式下，「30 分钟无操作自动退出」还有必要吗 → 结论：没有，且与「扩展随时能点开托盘设置」的联动目标冲突。改法不是再自启动一个独立常驻进程，而是把设置服务变成托盘进程的子生命周期。
- `settings-server.ps1`：新增 `[int]$ParentPid = 0`；`-IdleMinutes 0` 表示关闭空闲退出（默认仍 30，手动直接跑脚本时行为不变）。循环每约 5 秒检查父进程是否存活，父进程消失即退出（约 5–10 秒内）；状态 json 增加 `idleMinutes`、`parentPid` 字段。
- `tray.ps1`：新增 `Ensure-SettingsServer` 并在 `Invoke-AutoTick`（托盘启动立刻执行一次，之后每 60 秒）里调用：先 TCP 连 `127.0.0.1:47650`，连得上就认为已有服务（不重复拉起），连不上才以 `-NoBrowser -IdleMinutes 0 -ParentPid $PID` 启动隐藏实例；托盘退出后由子进程自己发现父进程消失并退出。`Open-SettingsGui` 不变（已有实例时新调用走 `/ping` 复用并用 `/open` 打开）。
- 当前生效：运行中的托盘 pid **6432** 是旧内存代码（不含新 Ensure），但已手动把设置服务以 `-ParentPid 6432 -IdleMinutes 0` 启动（pid **18876** / 47650），挂在它下面；托盘退出会带走服务，下次托盘重启时由新 `Ensure-SettingsServer` 自动拉起。用户**无需再专门从托盘菜单打开设置来维持入口**。
- 验证：`settings-server.ps1`、`tray.ps1` PowerShell 解析 0 错；假父进程（sleep 9 秒）+ 临时端口 47651 + `-NoBrowser -IdleMinutes 0 -ParentPid <dummy>` 实测：`/ping` 200、状态 `idleMinutes=0 parentPid=<dummy>`；假父进程退出后测试服务自行结束、状态文件由属主清理；真实 47650 服务 `/ping` 200、`/open?section=overview` 302 且 Location 带 token。
- 扩展侧同步：`options.html#tray` 的「30 分钟空闲退出」提示改为「随托盘常驻，托盘退出即停」；扩展版本 0.5.2（仅文案变化）。

### 设置页刷新不再 forbidden（2026-12-23 19:26）

- 现象：用户从 `/open` 跳转后地址栏里的 `?t=<token>` 被页面 JS 去掉（原设计「不把 token 留在地址栏」），刷新 `http://127.0.0.1:47650/#overview` 时请求不再带 token → 403 `forbidden`。这是原设置的固有缺陷，用新的固定入口后暴露。
- 修复（`settings-server.ps1`）：服务器在返回设置页 HTML 时下发会话 cookie `bsess=<本次token>; Path=/; HttpOnly; SameSite=Strict`；鉴权顺序为 `?t=` → `X-Token` 非空 → `Cookie: bsess=`，三者任一匹配即通过（修改类 API 仍受同样校验，无凭证请求仍 403）。页面 JS 不变（仍会把 token 从地址栏去掉）。同一实例存活期间（默认 30 分钟空闲退出）刷新、关闭再打开、站内 API 调用都正常。
- 验证：`curl` 走 `/open?section=overview` → 302 → 用带 `?t=` 的地址请求页面得到 `Set-Cookie: bsess=<token>; Path=/; HttpOnly; SameSite=Strict` → 仅带 cookie 请求 `GET /#overview` 返回 200、`GET /api/config` 返回 200；不带 token/cookie 的 `GET /` 返回 403。无头 Chrome 实测：`/open?section=overview` 加载后 URL 变为 `http://127.0.0.1:47650/#overview`，`Page.reload` 后仍显示概览页、12 个导航按钮、无 forbidden；截图 `.tmp\tray-settings-refresh-ok.png`。
- 服务已重启：新 pid 12852 / port 47650（旧实例已停）。旧标签页的 token/cookie 失效，从托盘菜单重新打开一次即可；之后可随意刷新。仍限制 30 分钟空闲退出：退出后需从托盘图标重新启动服务。

### 设置统合与联动（2026-12-23 19:10）

- 命名统一（与扩展 0.5.1 对齐）：`settings.schema.json` 中 `folders` 标题「收藏夹」→**「收藏夹设置」**、`deleted` 标题「已删除」→**「失效收藏」**（hash `#deleted` 保留）；新增 `extension` 段 **「扩展设置」**。`settings.html` 头部标题/概览按钮/已删除页标题/搜索入口/帮助文案同步改名并补 I18N（旧名仍可搜到）。
- 托盘 → 扩展：「扩展设置」页（按钮：打开扩展设置、保留与清理、导出与备份、导入、诊断日志、UP 活跃榜、托盘设置对照、活动档案、失效收藏（扩展库）；复制扩展设置地址/失效收藏地址/ID；功能名统一口径表）。`settings-server.ps1` 新增 `POST /api/open-extension`（X-Token + target 白名单），在本机查找 Chrome（优先）/Edge 并用 `Start-Process <browser> "chrome-extension://mmmmlaojoakhcpcndgkmeafpeklpcefp/..."` 打开固定 ID 的扩展页面；找不到浏览器返回 `{ok:false,error}`。
- 扩展 → 托盘：`settings-server.ps1` 默认监听固定回环端口 **47650**（`-Port` 可覆盖；被其他程序占用时回退随机端口）；若 47650 已有同服务实例，再次启动会探测 `/ping` 并直接打开已有服务的 `/open` 后退出。新增免令牌只读 `GET /ping` 与 `GET /open?section=<白名单>`（302 到 `http://127.0.0.1:47650/?t=<本次token>#<section>`）；所有修改类 API 仍需 X-Token/`?t=`。扩展设置页「托盘设置」与活动档案导航链接到 `/open?section=overview`（服务未运行时会连接失败，提示用户从托盘图标打开设置）。
- 服务已重启：新 pid 21620 / port 47650（`settings-server.json` 自动写）。验证：PS 解析 0 错、settings.html 脚本 `node --check` exit 0；`/ping` 200 `{"ok":true,"app":"bili-impression-settings"}`；`/open?section=extension` 302 且 Location 带 `?t=<token>#extension`；`POST /api/open-extension` 非法 target→400，`options`→`{"ok":true,"target":"options"}`（实际调起本机 Chrome，可能打开了一个扩展设置标签页）；无头截图 `.tmp\tray-settings-extension-after.png`、`.tmp\tray-settings-deleted-after2.png`。
- 限制：托盘运行中的托盘进程未重启，但其旧 `Open-SettingsGui` 调用新脚本不传 `-Port` 时默认即 47650，能复用已有实例；设置服务空闲 30 分钟仍会退出（保持原设计），此时扩展端链接需先从托盘图标打开一次设置。详见扩展仓库 `docs\设置中心-统一术语与联动-20261223.md`。

### 设置页「已删除」可用性（2026-12-23）

- `settings.html`：「已删除」页从只有时间范围升级为可用列表：搜索（标题/UP/BV/收藏夹/标签）、按收藏夹筛选、排序（失效时间新→旧/最近收藏/标题）、每页 50 条分页、复制筛选结果的 BV 列表（clipboard + fallback）、导出 CSV（UTF-8 BOM，列含 bvid/title/up/folder/invalidSince/known/favTime/play/danmaku/tags/link）、重置筛选；输入只刷新列表不丢焦点；接口截断时显示警示。页面文案注明这里是托盘总表口径。
- 设置页顶部搜索现在也覆盖自定义页面：搜「失效/已删除/UP/备份/收藏夹/帮助」等会给出页面直达按钮。
- `settings-server.ps1`：`Get-DeletedItems` 默认与缓存调用 `Limit` 从 300 提到 5000，`range=all` 不再截断（真实库实测 total=2117 / items=2117；30d=1）。服务需重启生效；本次已重启（新进程 pid 20904 / 随机端口 20047，`settings-server.json` 由服务自己更新）。
- 验证：PowerShell 解析 0 错；settings.html 脚本 `node --check` exit 0；无头 Chrome 打开运行中的设置页实测 `all` 50 行/43 页、搜索「的」186 条、收藏夹筛选 57 条、翻到第 2 页、无异常；搜索「失效」出现「已删除 / 失效收藏」页面按钮。截图 `.tmp\tray-settings-deleted-after.png`、`tray-settings-deleted-all.png`。
- 回滚：恢复 `.tmp\settings.html.bak-20261223`；把 settings-server.ps1 两处 `Limit 5000` 改回 `300` 并重启设置服务（从托盘菜单重新打开设置即可新起服务）。

### 首次流程（2026-12-08）

- `src\Launcher.cs` 重写：双击 exe 从单对话框变成 **5 步向导**（欢迎 / 数据目录 / 选项 / 安装 / 完成）。修复两个新用户必踩的坑：① **P0-A** 无 D 盘时备份目录默认 `C:\bili-backup`（普通用户不可写）→ 改为数据目录父目录下 `bili-backup`，并做可写探测；② **P0-B** 首次安装从不注册 `B-Tray`、`StartTray` 只能走最容易被杀软降完整性的直接拉 powershell 的 fallback → 向导内跑 `register-task.ps1 -Startup tray -Save -Yes`。完成页三个按钮：扫码登录 / 安装浏览器扩展 / 打开设置页。
- `tray.ps1` 托盘菜单新增「安装浏览器扩展」（已装时显示「扩展已安装」，并打开扩展管理页）：首次点击把 `<数据目录>\扩展\bili-impression` 复制好、按本机浏览器打开 `chrome://extensions` 或 `edge://extensions`、路径写剪贴板、弹四步说明；检测读 Chrome/Edge 的 `Local Extension Settings\<扩展ID>`（固定 ID 来自 `manifest.key`）。
- 新增 `build-installer.ps1` + `inno\B印象.iss` + `make-icon.ps1`：Inno Setup 6 **用户级安装器**，装到 `%LOCALAPPDATA%\B印象`（`PrivilegesRequired=lowest`，不需要管理员），`InitializeSetup` 检查 Windows 10 1809+ 与 PowerShell 5.1，卸载时明确提示数据目录保留；`dist-update\B印象-Setup-0.1.2-local.exe` 7.43 MB，包内已带扩展目录。注：Inno 6.7.3 官方安装包不带简体中文；我们取 kira-96 的翻译（Gitee 镜像）作为 `inno\ChineseSimplified.isl` 随包编译，安装界面为简体中文，英文可选。
- 新增 `tools\first-run-e2e.ps1`：用 UI Automation 驱动向导做端到端模拟（欢迎 → 目录 → 选项 → 安装 → 完成），校验 `config.json` 的 `DataRoot` 与 `B-Tray` 指向，并在 `finally` 里恢复原任务 XML。2026-12-08 实测通过（`D:\bili-newuser-sim\` 隔离目录，主配置未动）。

### 托盘内置调度（2026-12-01）

- `tray.ps1` 新增 `Invoke-AutoTick`（每 60 秒）：到 `config.json` 的 `Schedule` 时间就按 `Automation` 开关启动 `run-task.ps1 -Mode <mode>`，一次一个（沿用 `run-task` 的单实例锁）；最近一次尝试记在项目根 `automation-state.json`（mode → yyyy-MM-dd）。**托盘关掉就不再跑；下次打开时第一次 tick 按时间顺序补跑今天错过的任务**（用户 2026-12-01 要求：计划任务应该在托盘身上，手动关闭托盘就延后到下次打开）。首次运行的 state 文件用当天已有的 `run-<mode>-<date>-*.log` 播种，避免重复跑当天已完成的批次；tick 每次重读 state 文件。
- `register-task.ps1` 默认不再启用 OS 采集任务：`scheduled` 的项改为 `Disable-ScheduledTask`（不删除，回滚 = `Enable-ScheduledTask` 或 `-LegacyScheduledTasks` 重注册）；托盘自启任务与快捷方式逻辑不变。
- 实测 2026-12-01 08:23：把 `automation-state.json` 的 `favq` 改回昨天后重启托盘 → 08:23:25 补跑 `-Mode favq`，08:24:54 exit 0 写回今天，日志 `tray schedule: run-task -Mode favq`。七个 `DSH-Bili*` 任务全部 `Disabled`。

### 与 B印象 扩展的失效档案桥（2026-12-01）

- `tools\export-fav-invalid.ps1`（新）：把收藏总表里 `invalid=true` 的条目导出成 B印象 扩展能导入的 JSON（`{app:"bili-impression", version:1, kind:"fav-invalid", rows:[{bvid,title,upper,folder,favTime,invalid,invalidSince,invalidKnown}]}`）。数据路径全部读 `config.json`（`DataRoot` / `Dirs.Fav` / `Text.masterFile`），默认输出 `<DataRoot>\导出\收藏失效-<yyyyMMdd-HHmmss>.json`，UTF-8 **无 BOM**（BOM 会让扩展的 `JSON.parse` 抛错）；`-Master` / `-OutFile` 可覆盖。只读 master，不改任何数据。实测 2026-12-01：14191 行 / 2106 条失效 / 0 读错 → 412,929 B。扩展侧对应 `app/lib/import/favInvalid.ts` + `import:invalid` + 设置页「导入托盘收藏失效档案」。

### 计划任务（2026-11-30）

- **收藏每日滚动**：`collect.ps1` 新增 `-FavFreshPages N`（每夹从第 1 页扫 N 页，新收藏高优先）与 `-FavRollPages N`（从 `进度.json` 的 `roll:<folderId>` 游标扫 N 页，越界回绕到 1），`JsFavPage` 支持起始页；checkpoint 分 `f:<id>`（fav/滚动）与 `q:<id>`（favq），滚动模式不做 `exhausted` 删除对账。`run-task.ps1` 的 fav 改为 `-Fav -FavCheck -FavFreshPages 1 -FavRollPages 4`；`register-task.ps1` 的 `DSH-BiliFavs` 从 weekly 周日 05:00 改 **daily 04:50** 且 StartWhenAvailable；`config.json` 的 `Schedule.Favorites` 同步 04:50；一并注册 `B-Tray` 登录任务与启动快捷方式、`DSH-BiliWatchUps` 04:30。实测 2026-11-30 04:51–04:55（exit 0，14 夹 × 5 页，master 14100→14188 +70，roll 键 14）。详见 `docs/每日滚动-20261130.md`。

### 修复

- 采集不再"断网就死"：① 每次尝试前先做连通性预检（`curl.exe` 优先、`Invoke-WebRequest`
  兜底），不可达时按 15 秒间隔等待，上限 `NetWaitSec`（`collect.ps1` 默认 180 秒、
  `run-task.ps1` 默认 300 秒）后放行，日志明确写出是网络问题；② 标签页停在
  `chrome-error://` 错误页时立即判定这次尝试失败（实测 0.6 秒，原先要空等 20–40 秒的
  页面超时），把重试预算留给真正的重试；③ `run-task.ps1` 把自己的进度行也写进同一份
  run 日志（`[WRAP]` 前缀），调度器丢掉 stdout 之后，仍能看清每个尝试的开始时间。
  背景：2026-10-29 04:00 那次三次尝试全部落在 `chrome-error://chromewebdata/`，
  事后无法判断前十分钟发生了什么。

### 新增

- `collect.ps1 -Dynamic`（**仅本地**）：抓**特别关注** UP 的动态（`t.bilibili.com` 关注流），
  存 `<DataRoot>\动态\YYYY-MM-DD.jsonl`，字段 `id / type / mid / uname / pub_time / ts /
  title / url`，按 `id` 去重、可重复跑。在页面内 `fetch` 该接口不需要 WBI 签名
  （2026-10-29 实测 `code:0`）；默认取 2 页，`-DynamicPages N` 调。名录取自
  `关注\members.jsonl` 里 `tag=特别关注`（`tagid=-10`）的那批。
  实测：68 个特别关注 → 3 页 60 条 / 48 个作者 → 命中 1 条（当天只有 1 个特别关注发了）。

- 计划任务新增 `DSH-BiliDynamic`（每天 04:10，`run-task.ps1 -Mode dynamic`），与 04:00 的
  `DSH-BiliHistory` 共用同一个浏览器 profile、同一把单实例锁：历史还没跑完时它会直接让路
  退出（exit 9），不抢、不杀。`register-task.ps1` 的 `$Tasks` 表已含这一条，`-DryRun` 可先看。

- `content-write.ps1`（**仅本地，不进发布包**）：内容层写入侧。把下载器给你的 `.srt` /
  `.vtt` / `.ass`、弹幕 `.xml`、封面/截图，按 `docs/内容层.md` 规范化进
  `<DataRoot>\content\<BV>\`。`meta.json` 通过 `query.ps1` 取数（不另建元数据源）；
  弹幕只留 `per_minute` 与 `hot`（≤20 条），不存全量 XML。**不联网、不删除、永不碰
  `notes.json`**；`-DryRun` 只列计划，`-Validate` 按契约体检现有内容层（含
  `per_minute` 长度 = `ceil(duration/60)`、JPEG 魔数、目录名 BV 格式）。
  自测 `tools\content-writer-smoke.ps1` 51 项：合成素材 + 真实归档元数据 + 临时数据根，
  并断言真实归档的 `content\` 始终没有被创建。

- `mcp/server.ps1`：MCP stdio 服务（单文件、零依赖、纯 PowerShell 5.1），把 `query.ps1` /
  `report.ps1` 包成三个只读工具（`bili_query` / `bili_report` / `bili_content_stats`）。
  **不重写查询语义**：按白名单拼参数、`powershell.exe -File` 调原脚本、退出码 0 的 stdout
  原样返回；参数/协议错误走 JSON-RPC，脚本失败走 `isError`。报告只写 `%TEMP%` 并在
  `finally` 删除，数据根零写入（`mcp/smoke.ps1` 前后快照比对，54 项断言，约 36 秒）。
  接入与错误口径见 `docs/mcp.md`

- `query.ps1 -Text`：在标题、简介、UP、分区、收藏夹上做子串检索；首次自动建
  5.6 MB 紧凑索引（工具目录 `cache\`，不写 `DataRoot`），之后只扫索引并解析命中行。
  实测 1.4 万收藏 + 1.2 千观看：索引查询约 **0.5 秒**，原全表扫描约 **3.1 秒**；
  `-BuildIndex` / `-IndexInfo` / `-NoIndex` 管理，索引可随时删除重建
- `doctor.ps1`：全库只读体检（jsonl 解析、字段、重复、月份、孤儿详情、封面、备份年龄、
  磁盘与日志），支持 `-Json`；出现 ERROR 时退出码 1
- `restore.ps1`：备份恢复校验——按 `MANIFEST.json` 核对大小与 SHA-256，统计历史/收藏条数，
  `-CompareLive` 对比当前数据；只解压到临时目录，不写 `DataRoot`
- `build-release.ps1` 改为白名单：脚本与 `docs/` 都只打清单内的文件，
  `fetch.ps1`、`archive-articles.ps1`、`article-archive-limits.md` 不再可能混进包
- `docs/备份到别处.md`：把备份目标换成 Syncthing / 坚果云 / rclone 的具体改法，
  含"备份失败就别上传"的包装脚本示例
- `docs/功能清单.md`：公开前盘点——已有能力、可扩展项（附代价与风险）、明确不做的事
- README 新增「关于你的权利」：个人使用的边界、服务条款与著作权的区别、不对抗承诺
- `docs/demo/`：三张**合成数据**演示图（卡片 / 查询 / 报告）与生成说明，README 已引用
- `query.ps1 -OutList <path> [-UrlFormat]`：导出一行一个 id 的纯清单，交给外部下载器
  （Evolved / BBDown / yt-dlp）。至此"选片 → 外部下载"的闭环成了一个参数。
- `docs/自动化接口.md`：给其他 AI 的扩展指引——稳定接口表、三条硬约束、
  四个配方骨架（关键词 / 分P / 合集 / 同UP）、外部下载器接入方式与验收清单
  - 配方**只给骨架不实现**：主体程序保持"只读取数"，会改变外部状态的动作不进本仓
- `docs/第三方代码政策.md`：引入他人代码的三道门槛（许可明确且兼容 GPL-3.0、
  不进主体程序、两处署名）、实测许可清单、红区名单
- 新增 `docs/致谢.md`：只记**实际引入**的代码，当前为零
- `docs/风险与合规声明.md` 补“已有先例”：`SocialSisterYi/bilibili-API-collect` 于
  2026-01-28 收到 B 站律师函后删库停维，并据此限定 `fetch.ps1` 的定位与开源条件
- `docs/风险与合规声明.md` 新增“功能暴露面分级”：12 个脚本逐个标注风险级别，附
  公开前的切割清单。量化结论：约 90% 的法律风险集中在 0.8% 的代码里（WBI 签名 37 行）
- **公开就绪化（第一批）**：README 移除下载章节，改为“本工具不提供下载”；`自动化接口.md`
  增加“参数细节不展开”的约定与症状表（`-352` / `-403` / `v_voucher` 各代表什么），
  4.4 节改成只写目标与症状、不给参数；`AI-交接说明.md` 的 playurl 行同步收窄

### 改名

- 项目对外中文名改为 **B印象**（README 标题、`llms.txt`、快捷方式名、托盘前缀）。
  数据目录、备份目录、仓库名与计划任务名**未改**——改了会断掉已有数据与历史任务。

- `fetch.ps1`：单条视频取链与下载（WBI 签名 + CDN 直连）
  - 签名在 PowerShell 里算（.NET `MD5`），取链在浏览器页面内发，cookie 不出浏览器
  - 下载走 CDN 直链，**不带 cookie**；清单里不存会过期的直链
  - 实测 `x/player/wbi/playurl` 的三个必要条件：WBI 签名、播放器全套参数、
    页面必须在 `www.bilibili.com` 源下——缺一条就返回 `v_voucher`（风控票）
  - `-ListOnly` / `-Quality` / `-Dash`；不提供批量，也不内置 ffmpeg 合并
  - 产物 `<DataRoot>\下载\<bv>_<qn>.mp4` + `<bv>.json`（大小 / SHA256 / 清晰度）
- `drafts.ps1`：回复草稿脚手架（本地、永不发送）
  - `-Queue`：只读会话元数据，列出"谁在等你回"，不碰任何正文
  - `-Context -Talker <id>`：导出单个会话的上下文包（`.ctx.json` + 可读 `.md`）
  - `-Validate -Talker <id>`：校验回填的 `.reply.json`（schema / 字数 / 占位符残留）
  - 草稿目录随私信一起排除在备份与分享载荷之外
- `query.ps1`：只读取数接口（不联网、不写 `DataRoot`）
  - 按时间窗 / UP（名字或 UID）/ 分区 / 标题关键词 / BV 号 / 收藏夹筛选
  - `-Source history|fav|both`，两种来源输出**同一套字段名**
  - 默认 JSON 信封（`schema: 1`），`-Table` 给人看，`-OutFile` 落盘
  - 排序 `-Sort time|completion|duration` + `-Ascending`
- `share.ps1` + `share/` 模板：离线生成分享载荷（只生成、不发布）
  - `card.png`：用采集器同一个 Edge 无头渲染，2× 分辨率、自动裁掉底部空白
  - `card.html`：单文件总结卡片，封面 base64 内嵌，离线可开
  - `post.txt`：现成文案
  - `payload/`：`watch.jsonl` + `summary.json` + `manifest.json`（SHA256）+ `README.md`
  - `-NoTitles` 隐去标题并自动关闭封面墙（封面图上印着标题）
  - `-IncludeFavorites` / `-OnlyCard` / `-OnlyPack` / `-NoPng`
  - 时间范围支持 `lastNd` / `yyyy-MM` / `yyyy` / 显式 `-From -To`

### 修复

- `selftest.ps1` 的 `report.ps1` 检查不带 `-OutFile`，于是每次自检都往
  `<DataRoot>\报告\` 落一个 `report-*.md`——脚本头部却写着"no writes"。现在改指
  `%TEMP%\selftest-report.md`，自检对数据根恢复零写入（实测：跑完报告目录文件数不变）。

- `report.ps1` 把 `稍后观看.jsonl` 当成观看记录统计：历史条数虚高 133 条（1,337 → 实际
  1,204），并凭空多出一个 1970-01-01 活跃日。现在按 `config.json` 的 `watchLaterFile`
  显式排除，且跳过没有 `view_at` 的行。

- `report.ps1`：失效清单的表头写的是“条数”，内容却是 BV 号（应用 `linkText`）；
  标题括号里的数字是 `-Top` 上限而不是实际失效数，现在两个都给
- 公开前的隐私处理：README / `llms.txt` / `能力说明` / 本文件里的真实条数（收藏、封面、
  关注数）改成约数——精确数字配合 GitHub 账号本身就是指纹

## v0.1.0 — 2026-10-27

首个可用版本。

### 新增

- `collect.ps1`：基于 CDP 的采集器，凭据不出浏览器
  - 观看记录（每日增量，带游标与跨次去重）
  - 收藏夹（22 个夹、失效时间线、320px 封面快照）
  - 关注分组（特别关注 + 自建分组 + 近 30 天高频 UP）
- `run-task.ps1`：调度执行器（单实例锁 / 硬超时 / 有限重试 / 让路不杀）
- `backup-package.ps1`：AES-256 加密快照，双目标硬链接，内容未变不重打包
- `report.ps1`：离线报告，支持 `-Json`
- `setup.ps1`：首次安装，自动挑盘、生成配置
- `tray.ps1`：托盘图标（多尺寸 ICO、4× 超采样、仅采集中脉冲）
- `docs/`：数据契约、AI 交接说明、风险与合规声明
- `llms.txt`：给 AI 助手的精简入口

### 已知限制

- 历史接口上限约 1200 条，必须每日采集
- `is_finish` 字段不可用（1199 条中仅 1 条为 1）
- 7z 密码通过命令行传递，同机进程理论上可读
- 48px 图标由 128px 缩放而来，比例与 32px 不完全一致

### 实测数据

- 收藏 约 1.4 万条，其中 **14.9% 已失效**
- 封面 约 1.2 万张 / 110 MB
- 观看记录 1,201 条 / 9 天
