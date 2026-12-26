# Export invalid favourites from the tray master table as a B-impression JSON.
#
# The extension cannot read the G: archive itself, so this script is the
# one-way bridge:
#   <DataRoot>\<Dirs.Fav>\<Text.masterFile>          (jsonl, tray-written)
#     -> <DataRoot>\导出\收藏失效-<timestamp>.json    (this script)
#     -> extension options page "导入托盘收藏失效档案" (marks favs by bvid)
#
# The JSON shape is fixed and versioned; the extension validates
# app/version/kind before touching anything:
#   { app:"bili-impression", version:1, kind:"fav-invalid",
#     exportedAt, source, counts:{total,invalid,readErrors},
#     rows:[{bvid,title,upper,folder,favTime,invalid,invalidSince,invalidKnown}] }
#
# Usage:
#   pwsh -File tools\export-fav-invalid.ps1
#   pwsh -File tools\export-fav-invalid.ps1 -OutFile D:\tmp\fav-invalid.json
#   pwsh -File tools\export-fav-invalid.ps1 -Master <copy of master>.jsonl -OutFile <out>.json
#
# All data paths and file names come from config.json; this file stays ASCII
# on purpose (PS 5.1 reads UTF-8-without-BOM as ANSI, one Chinese byte would
# break parsing). Output is UTF-8 WITHOUT BOM: a BOM makes JSON.parse() throw
# in the extension, so Set-Content -Encoding UTF8 is not used here.
param(
    [string]$Master = '',
    [string]$OutFile = ''
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

$CfgPath = Join-Path $Root 'config.json'
if (-not (Test-Path -LiteralPath $CfgPath)) {
    Write-Host "config.json not found: $CfgPath"
    exit 2
}
$Cfg = [System.IO.File]::ReadAllText($CfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
if (-not $Cfg.DataRoot) {
    Write-Host 'config.json has no DataRoot'
    exit 2
}

$DataRoot = [string]$Cfg.DataRoot
$FavDir = '收藏备份'
if ($Cfg.Dirs -and $Cfg.Dirs.Fav) { $FavDir = [string]$Cfg.Dirs.Fav }
$MasterName = '收藏总表.jsonl'
if ($Cfg.Text -and $Cfg.Text.masterFile) { $MasterName = [string]$Cfg.Text.masterFile }

if (-not $Master) {
    $Master = Join-Path (Join-Path $DataRoot $FavDir) $MasterName
}
if (-not (Test-Path -LiteralPath $Master)) {
    Write-Host "master table not found: $Master"
    exit 2
}

if (-not $OutFile) {
    $ExportDir = Join-Path $DataRoot '导出'
    if (-not (Test-Path -LiteralPath $ExportDir)) {
        New-Item -ItemType Directory -Path $ExportDir | Out-Null
    }
    $OutFile = Join-Path $ExportDir ('收藏失效-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.json')
}
$OutDirFs = Split-Path -Parent $OutFile
if ($OutDirFs -and -not (Test-Path -LiteralPath $OutDirFs)) {
    New-Item -ItemType Directory -Path $OutDirFs | Out-Null
}

$Rows = New-Object System.Collections.Generic.List[object]
$Total = 0
$Bad = 0
$ReadErrors = 0

foreach ($line in [System.IO.File]::ReadLines($Master, [System.Text.Encoding]::UTF8)) {
    if (-not $line.Trim()) { continue }
    $Total++
    $o = $null
    try { $o = $line | ConvertFrom-Json } catch { $ReadErrors++; continue }
    if ($o.invalid -ne $true) { continue }
    $Bad++
    $Rows.Add([ordered]@{
        bvid         = [string]$o.bvid
        title        = [string]$o.title
        upper        = [string]$o.upper
        folder       = [string]$o.folder
        favTime      = [string]$o.fav_time
        invalid      = $true
        invalidSince = [string]$o.invalid_since
        invalidKnown = [bool]($o.invalid_known -eq $true)
    })
}

$Doc = [ordered]@{
    app        = 'bili-impression'
    version    = 1
    kind       = 'fav-invalid'
    exportedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
    source     = $Master
    counts     = [ordered]@{ total = $Total; invalid = $Bad; readErrors = $ReadErrors }
    rows       = $Rows.ToArray()
}

$Json = $Doc | ConvertTo-Json -Depth 5 -Compress
[System.IO.File]::WriteAllText($OutFile, $Json, $Utf8NoBom)

Write-Host ('total={0} invalid={1} readErrors={2}' -f $Total, $Bad, $ReadErrors)
Write-Host ('written: {0} ({1:N0} bytes)' -f $OutFile, (Get-Item -LiteralPath $OutFile).Length)
exit 0
