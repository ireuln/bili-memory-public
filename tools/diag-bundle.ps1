#requires -version 5.1
<#
  Build a redacted diagnostic bundle for testers (D306).
  Collects: logs, status.json, launcher.log, _ai\actions.jsonl, _ai\players.json.
  Never collects: 登录态, config.json, backup-secret.json, settings-server.json.
  Redacts user profile paths and token-like strings.
  ASCII-only script.
#>
[CmdletBinding()]
param(
    [string]$DataRootOverride = '',
    [string]$OutFile = '',
    [int]$Days = 7
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent (Split-Path -Parent $PSCommandPath)
$Cfg = $null
$cfgFile = Join-Path $Root 'config.json'
if (Test-Path $cfgFile) {
    try { $Cfg = [System.IO.File]::ReadAllText($cfgFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
}
if ($DataRootOverride) { $DataRoot = $DataRootOverride }
elseif ($Cfg -and $Cfg.DataRoot) { $DataRoot = [string]$Cfg.DataRoot }
else { $DataRoot = $Root }

if (-not $OutFile) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $OutFile = Join-Path ([Environment]::GetFolderPath('Desktop')) ("bili-diag-$stamp.zip")
}

$work = Join-Path $env:TEMP ('bili-diag-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $work -Force | Out-Null

function Copy-Redacted([string]$src, [string]$dstName) {
    if (-not (Test-Path $src)) { return }
    $text = ''
    try { $text = [System.IO.File]::ReadAllText($src, [System.Text.Encoding]::UTF8) } catch { return }
    $text = $text -replace [regex]::Escape($env:USERPROFILE), '%USERPROFILE%'
    $text = $text -replace 'C:\\Users\\[A-Za-z0-9._-]+', 'C:\Users\%USER%'
    $text = $text -replace '(?i)(SESSDATA|bili_jct|DedeUserID__ckMd5)\s*[=:]\s*[A-Za-z0-9%]+', '$1=***'
    $text = $text -replace '(?i)(X-Token|token)\s*[=:]\s*[A-Za-z0-9._-]{8,}', '$1=***'
    $dst = Join-Path $work $dstName
    $dir = Split-Path -Parent $dst
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [System.IO.File]::WriteAllText($dst, $text, (New-Object System.Text.UTF8Encoding($false)))
}

# status / launcher
Copy-Redacted (Join-Path $Root 'status.json') 'status.json'
Copy-Redacted (Join-Path $Root 'launcher.log') 'launcher.log'
Copy-Redacted (Join-Path $Root 'logs\launcher.log') 'launcher.log'

# logs directory from config
$logDirName = 'logs'
if ($Cfg -and $Cfg.Dirs -and $Cfg.Dirs.Log) { $logDirName = [string]$Cfg.Dirs.Log }
$logDir = Join-Path $DataRoot $logDirName
if (Test-Path $logDir) {
    $cut = (Get-Date).AddDays(-$Days)
    $i = 0
    foreach ($f in (Get-ChildItem $logDir -File -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -ge $cut } | Sort-Object LastWriteTime -Descending | Select-Object -First 40)) {
        $i++
        Copy-Redacted $f.FullName ('logs\' + $f.Name)
    }
}

# ai action logs
Copy-Redacted (Join-Path $DataRoot '_ai\actions.jsonl') '_ai\actions.jsonl'
Copy-Redacted (Join-Path $DataRoot '_ai\players.json') '_ai\players.json'

$manifest = @"
B-impression diagnostic bundle
generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
dataRoot: (redacted)
included: status.json, launcher.log, logs (last $Days days, up to 40 files), _ai\actions.jsonl, _ai\players.json
excluded: 登录态, config.json, backup-secret.json, settings-server.json
"@
[System.IO.File]::WriteAllText((Join-Path $work 'MANIFEST.txt'), $manifest, (New-Object System.Text.UTF8Encoding($false)))

if (Test-Path $OutFile) { Remove-Item $OutFile -Force }
Compress-Archive -Path (Join-Path $work '*') -DestinationPath $OutFile -Force
Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
[pscustomobject]@{ ok = $true; out = $OutFile } | ConvertTo-Json -Compress
