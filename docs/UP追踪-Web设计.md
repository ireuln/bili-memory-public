# UP 追踪 Web 化 · 设计（本地版）

> 2026-11-06。基于已跑通的 `scripts\ext\watch-ups.ps1` 和 B印象 本地版现有结构。
> 目标：可增删 UP、按标题前缀筛选、展示更新进度、更新弹窗提醒。

## 一、现状（已可用）

- `scripts\ext\watch-ups.ps1`：读 `ups.txt`（`mid,name`），查最新投稿，写 `<DataRoot>\UP动态\{state.json,updates.jsonl,last-run.json}`
- 实测风控：space 接口约 3 个触顶（-352），搜索接口约 5–6 个；冷却 60 秒恢复
- 已确认 7 个 UP 全部可查

## 二、配置（config.json 新增键）

```json
"WatchUps": [
  {
    "mid": "8272905",
    "name": "黑雪m",
    "prefixes": ["【AI全民制作人】", "《癫佬外传2》"],
    "enabled": true,
    "note": ""
  }
]
```

- `prefixes` 空数组 = 不筛，所有新投稿都算
- 标题命中任一前缀才算"要追的更新"
- `enabled=false` 跳过，但保留记录

## 三、API（scripts\settings-server.ps1，沿用现有 `/api/*` 模式）

| 路由 | 方法 | 作用 |
|---|---|---|
| `/api/ups` | GET | 列表：每个 UP 的 mid/name/prefixes/enabled + 最新 bvid/title/created + `isNew` |
| `/api/ups` | POST | `{action:"add\|remove\|update", up:{...}}`，写回 config.WatchUps |
| `/api/ups/check` | POST | 触发一次检测（后台跑 scripts\ext\watch-ups.ps1），返回 jobId |
| `/api/ups/status` | GET | `{running, done, total, current, newCount, errors[]}`，前端轮询 |
| `/api/ups/feed` | GET | 最近 N 条 `updates.jsonl`（用于弹窗和列表） |

实现要点：
- 增删只改 config.json，不直接改 state（state 由脚本维护）
- `check` 用 `Start-Process powershell -File scripts\ext\watch-ups.ps1`，把 stdout 写 `<DataRoot>\UP动态\last-run.json`，前端轮询 status
- 并发保护：`check` 期间拒绝二次触发（写 lock 文件）

## 四、UI（settings.html 新分区「UP 追踪」）

```
┌ UP 追踪 ──────────────────────────────┐
│ [+ 添加 UP]  [检查更新]  上次检查 02:17 │
│ ┌────────┬────────┬──────────┬────────┐ │
│ │ UP     │ 最新作品│ 前缀      │ 操作   │ │
│ ├────────┼────────┼──────────┼────────┤ │
│ │ 黑雪m  │ 文峰…  │ AI全民…   │ 删/暂停│ │
│ │ 星无   │ 是魏王…│ (全部)    │ 删/暂停│ │
│ └────────┴────────┴──────────┴────────┘ │
│ 进度：████████░░ 5/7  · 新增 4         │
└────────────────────────────────────────┘
```

- 添加：输入 `mid` 或空间链接 `space.bilibili.com/8272905`，自动解析；名字可手填，留空则第一次检测后回填
- 前缀：逗号分隔，保存时 trim
- 每行显示 `isNew` 标记（红点）
- 「检查更新」→ POST check → 每 1.5s 轮询 status → 完成刷新

## 五、弹窗提醒

两条通道，二选一或并存：

1. **浏览器**：settings.html 里 `Notification.requestPermission()`，轮询 `/api/ups/feed`，有新则 `new Notification(up + ' · ' + title)`。只在设置页打开时有效。
2. **系统 toast**：复用 `scripts\tray.ps1` 的 `Show-ToastNotice`（WinRT，第 1338 行）。给 `scripts\ext\watch-ups.ps1` 加 `-Notify`，检测到新时调用；需要把该函数抽到 `lib/notify.ps1` 供两边共用。

推荐：先做浏览器通知（零依赖），toast 作为后续。

## 六、scripts\ext\watch-ups.ps1 改造

1. 优先读 `config.WatchUps`，没有时回退 `ups.txt`（兼容）
2. 按 `prefixes` 过滤：命中的才计入「更新」，未命中也写 updates.jsonl 但标 `filtered:true`
3. 进度：运行中写 `progress.json`（`{done,total,current}`），完成后删
4. 风控：单次最多 `-MaxPerRun`（默认 4）个；失败加入 `retryQueue`，下次优先
5. `-Notify`：有命中时调 toast

## 七、验收

- 增删 UP 后 `config.json` 立即变化，刷新页面仍在
- 前缀筛选：造一条不匹配标题，应被标 `filtered`
- 检查更新：7 个 UP 分两批跑完，进度条走到 7/7
- 弹窗：有新作品时浏览器弹一条，且不重复弹同一个 bvid
- 风控：连续跑两次（间隔 <60s）第二次应自动跳过并提示「冷却中」

## 八、注意

- 改 `settings.html` / `scripts\settings-server.ps1` 后跑 `tools\regress.ps1` 和 `tools\check-encoding.ps1`
- `.ps1` 含中文必须 UTF-8 BOM
- 公开版暂不动；发版时再决定 `scripts\ext\watch-ups.ps1` 是否进发布白名单（低频只读，倾向可进）

## 九、实现备注（2026-11-06 后端完成）

- `config.json` 已写入 7 个 UP（从 `ups.txt` 迁移，`prefixes` 为空 = 不筛）；
  `config.example.json` 同步补了一个示例条目。
- `scripts\ext\watch-ups.ps1`：
  - 没有 `-Mids / -MidsFile` 时读 `config.WatchUps`（`enabled=false` 跳过）；
  - 标题命中任一 `prefix` 才算“要追的更新”；未命中也写 `updates.jsonl`，但带 `filtered:true`；
  - `-ProgressFile` 每查完一个 UP 写一次 `{running,done,total,current,newCount,errors}`；
  - `-MaxPerRun` 参数保留，默认 0（不限）。实测 7 个 UP 一次跑完约 24 秒，未启用分批。
- `scripts\settings-server.ps1` 新增 5 个路由，保持纯 ASCII：
  - `isNew` = 该 UP 的 `checkedAt` 与 `updates.jsonl` 最后一条命中记录（`filtered=false`）的时间差 ≤ 3 秒；
  - 冷却由服务端算：`last-run.at` 60 秒内再次检查返回 429 `{error:"cooldown",wait:N}`；
  - 并发保护：`progress.json` 的 `running` + 进程存活检查；
  - 子进程用 `powershell.exe -Command "& scripts\ext\watch-ups.ps1 ..."` 启动，**不要用 `-File`**：
    本机安全软件会拒绝 `-File` 进程发起的 .NET socket（WSAEACCES，`curl.exe` 子进程不受影响），
    `-Command` 正常；子进程命令行里也**不要再加 `-WindowStyle Hidden`**（会启动失败），
    `Start-Process -WindowStyle Hidden` 已够；`-EncodedCommand` 同样会被拦。
- 未做（留给 UI 阶段或后续）：浏览器通知 / 系统 toast、按 `-MaxPerRun` 分批续跑。
