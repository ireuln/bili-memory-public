# screenshot the B印象 settings page with headless Edge/Chrome
# usage: pwsh -File tools\shot-settings.ps1 -Theme dark -Width 1440 -Height 900
param(
    [ValidateSet('dark', 'light')][string]$Theme = 'dark',
    [int]$Width = 1440,
    [int]$Height = 900,
    [string]$Section = '',
    [string]$Out
)
$ErrorActionPreference = 'Stop'

$root = Split-Path -Parent $PSScriptRoot
$infoPath = Join-Path $root 'settings-server.json'
if (-not (Test-Path $infoPath)) {
    throw "settings-server.json 不存在。先从托盘打开设置页（会起 settings-server.ps1）"
}
$info = Get-Content $infoPath -Raw | ConvertFrom-Json
$url = [string]$info.url
if (-not $url) { throw "settings-server.json 里没有 url 字段" }
# 页面支持 ?theme=light|dark 覆盖，headless 默认跟随系统主题，不能靠它切
$sep = if ($url.Contains('?')) { '&' } else { '?' }
$url = $url + $sep + 'theme=' + $Theme
if ($Section) { $url = $url + '#' + $Section }

# 端口探活：服务 30 分钟空闲会自退，这里要给出可读的失败原因
try {
    $client = New-Object System.Net.Sockets.TcpClient
    $client.Connect('127.0.0.1', [int]$info.port)
    $client.Close()
} catch {
    throw ("设置服务没有在 127.0.0.1:{0} 监听（可能已空闲自退）。先从托盘打开一次设置页。" -f $info.port)
}

$edge = @(
    'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe',
    'C:\Program Files\Microsoft\Edge\Application\msedge.exe'
) | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $edge) {
    $edge = @(
        'C:\Program Files\Google\Chrome\Application\chrome.exe',
        'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe'
    ) | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $edge) { throw "找不到 Edge 或 Chrome" }

if (-not $Out) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $Out = Join-Path $root ('tools\shots\settings-{0}-{1}.png' -f $Theme, $stamp)
}
$outDir = Split-Path -Parent $Out
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
if (Test-Path $Out) { Remove-Item $Out -Force }

$flags = @(
    '--headless=new',
    '--disable-gpu',
    '--hide-scrollbars',
    '--no-first-run',
    '--disable-extensions',
    "--window-size=$Width,$Height",
    # 页面里的数据是异步 fetch 来的，给它时间把骨架屏换成真内容
    '--virtual-time-budget=5000',
    "--screenshot=$Out"
)
if ($Theme -eq 'dark') { $flags += '--force-dark-mode' }

& $edge @flags $url 2>$null | Out-Null
Start-Sleep -Milliseconds 800

if (-not (Test-Path $Out)) { throw "截图失败：Edge 没有产出文件（$Out）" }
$size = (Get-Item $Out).Length
if ($size -lt 2000) { throw "截图疑似空白（$size B）：$Out" }
"OK  {0}  {1} bytes" -f $Out, $size
