# Changelog

## Unreleased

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