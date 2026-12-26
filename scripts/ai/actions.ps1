#requires -version 5.1
<#
  B-impression AI action entry (D306 / scene vision).
  Logs every AI-triggered action with origin="ai" to <DataRoot>\_ai\actions.jsonl
  so AI actions are never mixed with manual user actions.

  Usage:
    powershell -File actions.ps1 -Action open -Bvid BV1xx... [-Fullscreen] [-Intent query|recommend|surprise|resume]
    powershell -File actions.ps1 -Action open -Url https://... [-Fullscreen]
    powershell -File actions.ps1 -Action log -ActionName favorite -Bvid BV1xx... -Intent query
#>
[CmdletBinding()]
param(
    [ValidateSet('open', 'log', 'find', 'play', 'download')]
    [string]$Action = 'open',
    [string]$Bvid,
    [string]$Url,
    [string]$Query,
    [int]$Limit = 10,
    [string]$LocalFile,
    [string]$Player = 'system',
    [string]$Downloader = '',
    [switch]$Fullscreen,
    [string]$Intent = 'query',
    [string]$SessionId = '',
    [string]$ActionName = '',
    [string]$DataRootOverride = '',
    [switch]$NoLog,
    [switch]$Online
)

$ErrorActionPreference = 'Stop'
$__biliScriptDir = Split-Path -Parent $PSCommandPath
$Root = $__biliScriptDir
$__biliRootProbe = $__biliScriptDir
while ($__biliRootProbe) {
    if (Test-Path -LiteralPath (Join-Path $__biliRootProbe 'lib\paths.ps1')) { $Root = $__biliRootProbe; break }
    $__biliRootParent = Split-Path -Parent $__biliRootProbe
    if (-not $__biliRootParent -or $__biliRootParent -eq $__biliRootProbe) { break }
    $__biliRootProbe = $__biliRootParent
}
$__biliPathsFile = Join-Path $Root 'lib\paths.ps1'
if (Test-Path -LiteralPath $__biliPathsFile) { . $__biliPathsFile } else {
    function Get-BiliScriptPath { param([string]$Name, [string]$Root = '') if (-not $Root) { $Root = $script:Root }; Join-Path $Root $Name }
}

$Cfg = $null
$cfgFile = Join-Path $Root 'config.json'
if (Test-Path $cfgFile) {
    try { $Cfg = [System.IO.File]::ReadAllText($cfgFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
}

if ($DataRootOverride) { $DataRoot = $DataRootOverride }
elseif ($Cfg -and $Cfg.DataRoot) { $DataRoot = [string]$Cfg.DataRoot }
else { $DataRoot = $Root }

if ($Bvid -and $Bvid -notmatch '^BV[0-9A-Za-z]{10}$') { throw "invalid bvid: $Bvid" }
$target = $null
if ($Action -eq 'find') {
    if (-not $Query) { throw 'need -Query for find' }
    $target = 'query:' + $Query
} elseif ($Action -eq 'play') {
    if (-not $LocalFile) { throw 'need -LocalFile for play' }
    $target = $LocalFile
} elseif ($Action -eq 'download') {
    if (-not $Bvid) { throw 'need -Bvid for download' }
    $target = 'https://www.bilibili.com/video/' + $Bvid
} elseif ($Bvid) { $target = 'https://www.bilibili.com/video/' + $Bvid }
elseif ($Url) { $target = $Url }
if (-not $target) { throw 'need -Bvid or -Url' }
$findOutput = ''

$actionId = [guid]::NewGuid().ToString('N')
$result = 'ok'
$errorText = ''

try {
    if ($Action -eq 'open') {
        $browser = $null
        if ($Cfg -and $Cfg.BrowserExe -and (Test-Path ([string]$Cfg.BrowserExe))) { $browser = [string]$Cfg.BrowserExe }
        if ($Fullscreen -and $browser) {
            Start-Process -FilePath $browser -ArgumentList @('--start-fullscreen', $target) | Out-Null
        } elseif ($browser) {
            Start-Process -FilePath $browser -ArgumentList @($target) | Out-Null
        } else {
            Start-Process $target | Out-Null
        }
    }
    if ($Action -eq 'find') {
        $q = Get-BiliScriptPath -Name 'query.ps1' -Root $Root
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $q -Title $Query -Json -Limit $Limit 2>&1
        $findOutput = ($out -join "`n")
        # The local query must parse as the query.ps1 JSON envelope. If it does not
        # (missing config.json / DataRoot, script error), the action is NOT a success.
        $localOk = $false
        $localItems = 0
        try {
            $parsed = $findOutput | ConvertFrom-Json
            if ($null -ne $parsed -and $parsed.PSObject.Properties['items']) { $localOk = $true; $localItems = @($parsed.items).Count }
        } catch { $localOk = $false }
        # Local-first: only when the archive has no hit (or -Online is given) ask Bilibili's
        # public search for candidates, so the AI can open a Bvid with -Action open.
        $onlineErr = ''
        $needOnline = [bool]$Online
        if (-not $needOnline -and $localOk -and $localItems -eq 0) { $needOnline = $true }
        if (-not $localOk) { $needOnline = $true }
        if ($needOnline) {
            try {
                $u = 'https://api.bilibili.com/x/web-interface/search/type?search_type=video&keyword=' + [uri]::EscapeDataString($Query)
                $r = Invoke-RestMethod -Uri $u -Headers @{ 'User-Agent' = 'Mozilla/5.0'; 'Referer' = 'https://www.bilibili.com/' } -TimeoutSec 15
                $onlineItems = @()
                if ($r -and $r.code -eq 0 -and $r.data -and $r.data.result) {
                    $onlineItems = @($r.data.result | Where-Object { $_.bvid } | Select-Object -First $Limit | ForEach-Object {
                        [pscustomobject]@{
                            bvid = [string]$_.bvid
                            title = ([string]$_.title -replace '<[^>]+>', '')
                            author = [string]$_.author
                            duration = [string]$_.duration
                            play = $_.play
                        }
                    })
                }
                $onlineObj = [pscustomobject]@{ online = $true; query = $Query; code = $(if ($r) { $r.code } else { $null }); items = $onlineItems }
                if (-not ($r -and $r.code -eq 0)) { $onlineErr = 'online search code=' + $(if ($r) { $r.code } else { 'null' }) }
                $findOutput = $findOutput + "`n" + ($onlineObj | ConvertTo-Json -Depth 5 -Compress)
            } catch {
                $onlineErr = $_.Exception.Message
                $errObj = [pscustomobject]@{ online = $true; query = $Query; error = $_.Exception.Message; items = @() }
                $findOutput = $findOutput + "`n" + ($errObj | ConvertTo-Json -Depth 5 -Compress)
            }
        }
        if (-not $localOk) {
            $result = 'error'
            $errorText = 'local archive query failed (config.json / DataRoot missing?). Run setup.ps1 -Yes -DataRoot <path> or pass -DataRootOverride <path>. Online fallback: ' + $(if ($onlineErr) { $onlineErr } else { 'ok' })
        }
    }
    if ($Action -eq 'play') {
        if (-not (Test-Path -LiteralPath $LocalFile)) { throw "local file not found: $LocalFile" }
        $full = [System.IO.Path]::GetFullPath($LocalFile)
        $played = $false
        # S4: when dandanplay remote access is on, map the local file to its library Id and ask it to play.
        if ($Player -eq 'dandanplay') {
            try {
                $lib = Invoke-RestMethod -Uri 'http://127.0.0.1:808/api/v1/library' -TimeoutSec 20
                $leaf = [System.IO.Path]::GetFileName($full)
                $hit = @($lib) | Where-Object { $_.Path -and ([string]$_.Path).ToLowerInvariant() -eq $full.ToLowerInvariant() } | Select-Object -First 1
                if (-not $hit) { $hit = @($lib) | Where-Object { $_.Name -and ([string]$_.Name).ToLowerInvariant() -eq $leaf.ToLowerInvariant() } | Select-Object -First 1 }
                if ($hit) {
                    Invoke-RestMethod -Uri ('http://127.0.0.1:808/api/v1/load/id/' + [string]$hit.Id) -TimeoutSec 20 | Out-Null
                    $played = $true
                }
            } catch { }
        }
        if (-not $played) {
            $playersFile = Join-Path $DataRoot '_ai\players.json'
            $exe = $null
            if (Test-Path $playersFile) {
                $pl = Get-Content $playersFile -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($Player -eq 'dandanplay' -and $pl.dandanplay) { $exe = [string]$pl.dandanplay }
                elseif ($Player -eq 'mpv' -and $pl.mpv) { $exe = [string]$pl.mpv }
            }
            if ($exe) { Start-Process -FilePath $exe -ArgumentList @($LocalFile) | Out-Null }
            elseif ($Player -eq 'dandanplay') { Start-Process ('ddplay:' + $LocalFile) | Out-Null }
            else { Start-Process $LocalFile | Out-Null }
        }
    }
    if ($Action -eq 'download') {
        $dlRoot = Join-Path $DataRoot ([string][char]0x4E0B + [char]0x8F7D)
        $dlDir = Join-Path $dlRoot $Bvid
        if (-not (Test-Path $dlDir)) { New-Item -ItemType Directory -Path $dlDir -Force | Out-Null }
        $meta = [ordered]@{ bvid = $Bvid; url = $target; downloadedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK'); origin = 'ai' }
        ($meta | ConvertTo-Json -Compress) | Set-Content -Path (Join-Path $dlDir 'meta.json') -Encoding UTF8
        if ($Downloader -and (Test-Path $Downloader)) {
            Start-Process -FilePath $Downloader -ArgumentList @($target, '-P', $dlDir) | Out-Null
        }
    }
    # Action 'log' only records the AI action (e.g. favorite / watch-later performed elsewhere).
} catch {
    $result = 'error'
    $errorText = $_.Exception.Message
}

if (-not $NoLog) {
    $aiDir = Join-Path $DataRoot '_ai'
    try {
        if (-not (Test-Path $aiDir)) { New-Item -ItemType Directory -Path $aiDir -Force | Out-Null }
        $rec = [ordered]@{
            ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:ssK')
            actionId = $actionId
            action = $(if ($Action -eq 'log' -and $ActionName) { $ActionName } else { $Action })
            target = $target
            params = @{ fullscreen = [bool]$Fullscreen }
            intent = $Intent
            sessionId = $SessionId
            origin = 'ai'
            result = $result
        }
        $line = ($rec | ConvertTo-Json -Compress -Depth 5)
        Add-Content -Path (Join-Path $aiDir 'actions.jsonl') -Value $line -Encoding UTF8
    } catch { }
}

[pscustomobject]@{ ok = ($result -eq 'ok'); actionId = $actionId; action = $Action; target = $target; origin = 'ai'; error = $errorText; output = $findOutput } | ConvertTo-Json -Compress
if ($result -ne 'ok') { exit 1 }
