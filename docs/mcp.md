# MCP 接入（query / report 的 stdio 封装）

> 给别的 AI 客户端（Claude Desktop、IDE 里的 agent、各种 harness）用的只读入口。
> 它**不重新实现**查询：参数原样拼给 `scripts\query.ps1` / `scripts\ops\report.ps1`，退出码 0 就把 stdout 原样交回去。
> 所以查询语义、字段名、信封结构仍以 [`数据契约.md`](数据契约.md) 与 `scripts\query.ps1` 为准，这里只多一层传输。

## 它是什么

```
MCP 客户端 ──JSON-RPC over stdio──> mcp\server.ps1 ──powershell -File──> scripts\query.ps1 / scripts\ops\report.ps1
                                                                          （只读，不联网）
```

- 单文件、零依赖、纯 ASCII 的 PowerShell 5.1 脚本，**不需要 Node、不需要 pip/npm**。
- 三个工具，全部只读：`bili_query`、`bili_report`、`bili_content_stats`。
- 不做下载、上传、发送、采集、备份；不碰浏览器登录态。

## 前提

- Windows + `powershell.exe`（5.1 即可，装不装 PS7 都行）。
- `config.json` 里的 `DataRoot` 指向你的归档目录（与命令行工具共用同一份配置）。
- 只读权限就够了：服务端不会在数据根里创建或修改任何文件。

## 客户端配置

MCP 客户端普遍用 `command + args` 描述 stdio 服务（字段名各家不同，VS Code 在 `mcp.json`，Claude Desktop 在 `claude_desktop_config.json`）：

```json
{
  "mcpServers": {
    "bili-memory": {
      "command": "powershell.exe",
      "args": [
        "-NoProfile",
        "-ExecutionPolicy", "Bypass",
        "-File", "C:\\path\\to\\bili-memory\\mcp\\server.ps1"
      ]
    }
  }
}
```

路径按实际安装位置改。服务端默认从自己的上一级目录找 `scripts\query.ps1`，所以只要 `mcp\` 和这些脚本在同一个仓库里，就不必配 `BILI_ROOT`。

### DSH（本机实测过）

DSH 不直接读上面那段 JSON，而是从**配置型 bundle** 里插入 MCP 客户端条目（`@deepseek-ai/dsh-mcp-client`），装法：

```yaml
# cordis.patch.yml
- insert:
    - id: bili-memory-mcp
      name: '@deepseek-ai/dsh-mcp-client'
      config:
        serverName: bili
        transport: stdio
        command: 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe'
        args:
          - '-NoProfile'
          - '-ExecutionPolicy'
          - 'Bypass'
          - '-File'
          - '<仓库绝对路径>\mcp\server.ps1'
        cwd: '<仓库绝对路径>'
        toolCallTimeoutMs: 130000
        failOnStartupError: true
```

`package.json` 声明 `"dsh": { "bundle": { "patch": "./cordis.patch.yml" } }`，再配 `locale/en.json` 与 `locale/zh.json` 的 `meta.title` / `meta.description` 和一张 icon（插件列表会显示它们），最后用插件管理器装这个目录。

实测结果（2026-10-28，`desktop` 档）：

- 装完**热加载生效**，不必重启；工具名变成 `mcp__bili__bili_query` / `mcp__bili__bili_report` / `mcp__bili__bili_content_stats`。
- 四条真实调用全过：`source=history, limit=2` 返回信封原文（中文标题正常）；`content_stats` 正常；`report format=summary` 给出 1229 / 14026 / 78.26h；`limit=0` 被客户端显示为**调用失败**并带上 `'limit' must be between 1 and 200`（错误没有被吞成成功）。
- 调用后 `报告\` 文件数不变，`%TEMP%` 里没有残留报告。
- `toolCallTimeoutMs` 设 130 秒，让服务端自己的 120 秒报告超时先生效，避免客户端先掐断。

两个注意点：

- bundle 是**链接**到安装目录的，别挪动或删除 workspace 里那个目录，否则下次启动连接失效。
- 接上后工具 schema 会进入每次请求（约几百 token）；不用时把 bundle 停用即可。

## 工具

| 工具 | 入参 | 返回 |
|---|---|---|
| `bili_query` | `from` `to` `up` `tag` `title` `text` `bvid` `folder`（字符串，可空）；`source`=`history`\|`fav`\|`both`（默认 both）；`limit` 1–200（默认 50）；`sort`=`time`\|`completion`\|`duration`；`ascending`；`with_content` | `scripts\query.ps1` 的 JSON 信封**原样**（`schema=1`、`generated`、`query` 回显、`matched`、`returned`、`items[]`） |
| `bili_report` | `top_n` 5–100（默认 15）；`format`=`summary`\|`markdown`\|`both`（默认 both） | `format=both` 时为 `{"summary": {...}, "markdown": "..."}`；`summary` 是 `scripts\ops\report.ps1 -Json` 的原样输出 |
| `bili_content_stats` | 无 | `-ContentStats` 信封原样（`path` / `exists` / `items` / `bytes` / `oldest` / `newest` / `level`） |

几处刻意的取舍：

- `limit` 上限 200：结果是要喂给模型的，`matched` 仍然报告真实总数，需要更多就分页取。
- `source` 默认 `both`（与命令行默认 `history` 不同）：客户端问"我看过/存过什么"时两边都该看。信封里的 `query.source` 会如实回显，不含糊。
- 日期格式、匹配方式（大小写不敏感的字面子串）全部由 `scripts\query.ps1` 决定。服务端只挡类型、枚举、长度这类"明显写错"的参数，不复制一份日期解析逻辑，避免两边漂移。

## 错误口径

分两层：协议/参数写错 → JSON-RPC error；数据/脚本层面失败 → `isError: true` + 可读文本。

| 情形 | 返回 |
|---|---|
| 请求不是合法 JSON | `-32700`，`id: null` |
| 未知方法 | `-32601` |
| 未知工具、未知参数、类型/枚举/范围错误 | `-32602`，消息里写字段名与允许值 |
| `scripts\query.ps1` 退出 2 / 3 / 1 | `isError`，形如 `scripts\query.ps1: argument or config error (exit 2): ERROR: cannot parse -From "..."` |
| 脚本退出 0 但输出不是 JSON | `isError`，附前 500 字符 |
| 超时（默认 30s / 报告 120s） | 杀进程树，`isError`：`timeout after 30000 ms` |
| 0 命中 | **不是错误**：`matched=0 returned=0` |

依据：`scripts\query.ps1` 把诊断都用 `Write-Host` 写到 stdout，stderr 基本为空，退出码只有 0/1/2/3，所以"非 0 就把 stdout 当错误文本"不会和正常 JSON 混流。

## 只读保证

1. 文件白名单固定：**不会**传 `-OutFile`、`-OutList`、`-BuildIndex`、`-Table`、`-IndexDir`。
2. 唯一可能的写入：`-Text` 查询时 `scripts\query.ps1` 会重建 `<仓库>\cache\query-index-*.jsonl`（既有契约：不在数据根、可随时删）。设 `BILI_MCP_NO_CACHE=1` 后改用 `-NoIndex` 全扫，**一个字节都不写**。
3. `bili_report` 一定带 `-OutFile %TEMP%\bili-mcp-report-<guid>.md`——不带的话 `scripts\ops\report.ps1` 会往数据根的报告目录落文件；读到内容后在 `finally` 里删掉。
4. 数据根下的目录一律不创建：报告目录不存在时直接报错，而不是让 `scripts\ops\report.ps1` 现建一个。
5. 子进程的 stdin 被立刻关闭，不会去读客户端写进来的协议流。

`mcp\smoke.ps1` 会在跑测前后对数据根做两层 (路径, 大小, mtime) 快照并比对，这条不是靠自觉。

## 性能（2026-10-28 实测：1227 条观看、14026 条收藏、索引 15255 行）

| 调用 | 耗时 |
|---|---|
| `bili_query` `source=history` | 0.9 s |
| `bili_query` `source=fav` | 3.4 s |
| `bili_query` `source=both`（默认） | 3.8 s |
| `bili_query` 带 `-Text`，索引已就绪 | 0.6 s |
| `bili_query` 带 `-Text`，`BILI_MCP_NO_CACHE=1` 全扫 | 3.0 s |
| `bili_report` | 8.0 s |
| `bili_content_stats` | 0.3 s |

收藏表整表扫描是大头。**能写 `source=history` 就别用默认 `both`**，单次调用能省 3 秒。

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `BILI_ROOT` | `mcp\` 的上一级目录 | 脚本所在仓库位置 |
| `BILI_PS` | `powershell.exe` | 换解释器时用（一般不用改） |
| `BILI_MCP_NO_CACHE` | 未设置 | `=1`：`-Text` 不建索引、零写入 |
| `BILI_QUERY_TIMEOUT_MS` | 30000 | 单次查询超时 |
| `BILI_REPORT_TIMEOUT_MS` | 120000 | 报告超时 |

`config.json` 只在服务端启动时读一次：改了 `DataRoot` 要重启客户端（或让它重连）才生效。

## 自测

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\mcp\smoke.ps1
```

它像真客户端一样拉起服务端、走完整协议，共 54 项断言（握手 / 工具清单 / 查询回查 / 中文参数 / 引号注入 / 参数错误 / 报告 / 数据根零差异 / `scripts\ops\selftest.ps1` 回归），约 36 秒，退出码 0 才算过。

注入那条值得单独说：测试值形如 `x" -OutFile "C:\...\bili-mcp-pwn.json" "`，判据是它必须原样出现在回显里、且那个文件不能出现——**多一个空格都不算过**。

## 已知限制

- **串行处理**：一次只跑一个工具调用，`bili_report` 的 8 秒里其他请求排队（客户端会显示等待）。MCP 客户端能接受，但没有并发。
- **不改写语义**：查得准不准，取决于 `scripts\query.ps1`；本服务只做传输与参数校验。要改查询行为请改 `scripts\query.ps1`，两边自动一致。
- **`report_file` 是已删除的临时路径**：`bili_report` 返回的摘要里有 `report_file`，它指向 `%TEMP%` 里那个已经被删掉的中间文件；要看正文请读同一返回里的 `markdown` 字段（或直接 `format=markdown`）。字段原样返回是有意为之，不去改写 `scripts\ops\report.ps1` 的输出。
- **不进发布包**：`build\build-release.ps1` 的脚本与目录白名单都不含 `mcp\`，所以打包产物里没有这个服务（公开版移植另行决定）。
- **不做** resources / prompts / sampling / HTTP 传输 / 图片内容。
- `scripts\ops\selftest.ps1` 的 `scripts\ops\report.ps1` 检查自 2026-10-28 起带 `-OutFile %TEMP%`，不再往数据根写报告；更早的运行会留下 `report-*.md`。
