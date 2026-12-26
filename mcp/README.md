# mcp/ — 只读 MCP stdio 服务

`server.ps1` 是给其他 AI 客户端（Claude Desktop、IDE agent、各种 harness）用的只读入口：把 `scripts\query.ps1` / `scripts\ops\report.ps1` / 内容统计的 stdout 原样转回，不重新实现查询语义。

| 文件 | 用途 |
|---|---|
| `server.ps1` | 单文件、零依赖、纯 ASCII 的 PowerShell 5.1 MCP 服务端；一行一个 JSON-RPC 对象，UTF-8 字节流走 stdin/stdout，不走 HTTP、不需要 Node/SDK |
| `smoke.ps1` | 像真实 MCP 客户端一样驱动服务端的端到端自测：JSON-RPC 契约 + 数据根前后快照对比（`-SkipSelftest` 可跳过 selftest 回归步骤） |

## 工具（全部只读）

| 工具 | 对应实现 |
|---|---|
| `bili_query` | `scripts\query.ps1` 的白名单参数子集 |
| `bili_report` | `scripts\ops\report.ps1`，报告只写到 `%TEMP%` 并在结束时删除 |
| `bili_content_stats` | 只读内容层统计 |

## 只读保证

- 服务端不会在 `DataRoot` 下创建或修改任何文件；唯一的可选写入是 `query.ps1 -Text` 的文本搜索索引缓存（位于工具目录 `cache\`，可删）。设 `BILI_MCP_NO_CACHE=1` 强制 `-NoIndex`，零写入但更慢。
- 永不传 `-OutFile` / `-OutList` / `-BuildIndex` / `-Table` / `-IndexDir`；永不调用 `collect.ps1`、`fetch.ps1`、`share.ps1`、`drafts.ps1`、`run-task.ps1`、`backup-*.ps1`、`uninstall.ps1`；无网络、无浏览器、无托盘、不碰登录态。
- 环境变量：`BILI_ROOT`（工具根，默认脚本所在目录的上一级）、`BILI_PS`（powershell 可执行文件）、`BILI_QUERY_TIMEOUT_MS`（默认 30000）、`BILI_REPORT_TIMEOUT_MS`（默认 120000）。

## 客户端配置与自测

```json
{
  "mcpServers": {
    "bili-memory": {
      "command": "powershell.exe",
      "args": ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "C:\\path\\to\\bili-memory\\mcp\\server.ps1"]
    }
  }
}
```

完整参数、DSH 接入与示例见 [`docs\mcp.md`](../docs/mcp.md)。自测：

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\mcp\smoke.ps1
```

本目录不随发布包（`build\build-release.ps1` 不复制 `mcp\`）；在仓库内或安装目录旁保留 `mcp\` 与 `scripts\` 同级即可运行。
