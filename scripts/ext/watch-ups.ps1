#requires -version 5.1
<#
  watch-ups.ps1 - 追踪关注 UP 主的最新投稿（只读、匿名、低频）

  读 config.json 的 DataRoot；输出到 <DataRoot>\<Dirs.WatchUp>\（默认 "UP动态"）：
    state.json      每个 mid 上次看到的最新 bvid + 已见 bvid 列表 + UP 名
    updates.jsonl   每次检测到的新投稿（追加，不重写）
    last-run.json   本次运行摘要

  用法：
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\ext\watch-ups.ps1 -MidsFile .\ups.txt
    powershell.exe ... -Mids 8272905,3051837
    powershell.exe ... -Mids 8272905 -DryRun     # 只看结果，不写 state/updates

  MidsFile 每行 "mid[,name]"；name 可选，没有就用 state 里上次记下的名字。
  查询顺序：有名字 -> 搜索接口（实测宽松）；没有再走 WBI space 接口。
  两条都失败就跳过，不重试轰炸。
#>
[CmdletBinding()]
param(
    [string[]]$Mids = @(),
    [string]$MidsFile = '',
    [int]$PerUp = 3,
    [int]$DelayMs = 2000,
    [int]$MaxPerRun = 0,
    [string]$ProgressFile = '',
    [switch]$DryRun
)
$ErrorActionPreference = 'Continue'
try {
    $script:OutEncoding = New-Object System.Text.UTF8Encoding($false)
    [Console]::OutputEncoding = $script:OutEncoding
    $OutputEncoding = $script:OutEncoding
} catch { }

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
$CfgPath = Join-Path $Root 'config.json'
if (-not (Test-Path $CfgPath)) { throw ("config.json not found: " + $CfgPath) }
$Cfg = [System.IO.File]::ReadAllText($CfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$DataRoot = [string]$Cfg.DataRoot
if (-not $DataRoot) { throw 'config.json has no DataRoot' }
$UpName = 'UP动态'
if ($Cfg.Dirs.PSObject.Properties['WatchUp'] -and $Cfg.Dirs.WatchUp) { $UpName = [string]$Cfg.Dirs.WatchUp }
$OutDir = Join-Path $DataRoot $UpName
if (-not $DryRun) { New-Item -ItemType Directory -Force -Path $OutDir | Out-Null }

$Ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'
$Ref = 'https://www.bilibili.com/'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------- WBI（与 archive-articles 同表）
$WbiTable = @(
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
    27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
    37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
    22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52
)
function Get-MixinKey([string]$ImgKey, [string]$SubKey) {
    $raw = $ImgKey + $SubKey
    if ($raw.Length -lt 64) { throw ('WBI keys look truncated: ' + $raw.Length) }
    $sb = New-Object System.Text.StringBuilder
    foreach ($idx in $WbiTable) { [void]$sb.Append($raw[$idx]) }
    return $sb.ToString().Substring(0, 32)
}
function Get-SignedQuery([hashtable]$Params, [string]$MixinKey) {
    $sorted = @{}
    foreach ($k in $Params.Keys) { $sorted[$k] = [string]$Params[$k] }
    $sorted['wts'] = [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $parts = New-Object System.Collections.ArrayList
    foreach ($k in ($sorted.Keys | Sort-Object)) {
        $v = [regex]::Replace([string]$sorted[$k], "[!'()*]", '')
        [void]$parts.Add($k + '=' + [Uri]::EscapeDataString($v))
    }
    $query = $parts -join '&'
    $md5 = [Security.Cryptography.MD5]::Create()
    try { $hash = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($query + $MixinKey)) }
    finally { $md5.Dispose() }
    $wrid = ([BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    return $query + '&w_rid=' + $wrid
}
function Get-WbiKeys {
    $h = @{ 'User-Agent' = $Ua; 'Referer' = $Ref }
    for ($i = 0; $i -lt 3; $i++) {
        try {
            $nav = Invoke-RestMethod -Uri 'https://api.bilibili.com/x/web-interface/nav' -Headers $h -TimeoutSec 25
            $img = ([string]$nav.data.wbi_img.img_url).Split('/')[-1].Split('.')[0]
            $sub = ([string]$nav.data.wbi_img.sub_url).Split('/')[-1].Split('.')[0]
            if ($img -and $sub) { return @{ Img = $img; Sub = $sub } }
        } catch { }
        Start-Sleep -Seconds 3
    }
    throw 'cannot get WBI keys from nav (guest)'
}
function Invoke-JsonGet([string]$Url, [int]$Retry = 2) {
    $h = @{ 'User-Agent' = $Ua; 'Referer' = $Ref; 'Accept' = 'application/json, text/plain, */*' }
    for ($i = 0; $i -lt $Retry; $i++) {
        try { return Invoke-RestMethod -Uri $Url -Headers $h -TimeoutSec 30 }
        catch { Start-Sleep -Seconds (2 + $i * 2) }
    }
    throw ('request failed: ' + $Url)
}
function Clean-Title([string]$t) {
    if (-not $t) { return '' }
    return ([regex]::Replace($t, '<[^>]+>', '') -replace '&quot;', '"' -replace '&amp;', '&' -replace '&#39;', "'")
}

# ---------------------------------------------------------------- 目标整理
$targets = New-Object System.Collections.ArrayList
function Add-Target([string]$Mid, [string]$Name, $Prefixes = @()) {
    $m = ([string]$Mid).Trim()
    if (-not $m) { return }
    $pfx = @()
    if ($Prefixes) { $pfx = @($Prefixes | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ }) }
    $existing = $targets | Where-Object { $_.mid -eq $m } | Select-Object -First 1
    if ($existing) {
        if ($Name) { $existing.name = $Name.Trim() }
        if ($pfx.Count -gt 0) { $existing.prefixes = $pfx }
        return
    }
    [void]$targets.Add([pscustomobject]@{ mid = $m; name = $(if ($Name) { $Name.Trim() } else { '' }); prefixes = $pfx })
}
foreach ($m in $Mids) { Add-Target $m '' }
if ($MidsFile) {
    if (-not (Test-Path $MidsFile)) { throw ("MidsFile not found: " + $MidsFile) }
    foreach ($line in (Get-Content $MidsFile)) {
        $t = $line.Trim()
        if (-not $t -or $t -match '^#') { continue }
        $parts = $t.Split(',', 2)
        Add-Target $parts[0] $(if ($parts.Count -gt 1) { $parts[1] } else { '' })
    }
}
# No explicit list: use config.WatchUps (prefixes travel with each entry).
if ($targets.Count -eq 0 -and $Cfg.PSObject.Properties['WatchUps']) {
    foreach ($w in @($Cfg.WatchUps)) {
        if (-not $w) { continue }
        if ($w.PSObject.Properties['enabled'] -and $w.enabled -eq $false) { continue }
        $pfx = @()
        if ($w.PSObject.Properties['prefixes'] -and $w.prefixes) { $pfx = @($w.prefixes) }
        Add-Target ([string]$w.mid) ([string]$w.name) $pfx
    }
}
if ($targets.Count -eq 0) { throw 'need -Mids or -MidsFile, and config.WatchUps is empty' }
if ($MaxPerRun -gt 0 -and $targets.Count -gt $MaxPerRun) {
    $targets = @($targets | Select-Object -First $MaxPerRun)
}

# ---------------------------------------------------------------- state
$statePath = Join-Path $OutDir 'state.json'
$state = @{}
if (Test-Path $statePath) {
    try {
        $raw = [System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($p in $raw.PSObject.Properties) { $state[$p.Name] = $p.Value }
    } catch { Write-Host ("[warn] state.json unreadable, starting fresh: " + $_.Exception.Message) }
}
foreach ($t in $targets) {
    if (-not $t.name -and $state.ContainsKey($t.mid) -and $state[$t.mid].up) { $t.name = [string]$state[$t.mid].up }
}

# Progress file (read by settings-server.ps1 /api/ups/status). One write per
# UP so the settings page can show "done x / total y" while this runs.
function Write-UpProgress($Obj) {
    if (-not $ProgressFile) { return }
    try {
        $dir = Split-Path -Parent $ProgressFile
        if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        [System.IO.File]::WriteAllText($ProgressFile, ($Obj | ConvertTo-Json -Depth 6), $script:OutEncoding)
    } catch { }
}
$prog = @{
    running   = $true
    done      = 0
    total     = $targets.Count
    current   = ''
    newCount  = 0
    errors    = @()
    startedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    pid       = $PID
}
Write-UpProgress $prog

Write-Host '[1/3] WBI keys'
$keys = Get-WbiKeys
$mixin = Get-MixinKey $keys.Img $keys.Sub

function Query-Search([string]$Name, [int]$N) {
    $q = [Uri]::EscapeDataString($Name)
    $url = 'https://api.bilibili.com/x/web-interface/search/type?search_type=video&keyword=' + $q + '&order=pubdate&page=1'
    $r = Invoke-JsonGet $url -Retry 2
    if ($null -eq $r -or $r.code -ne 0 -or -not $r.data.result) { return $null }
    $items = @($r.data.result | Where-Object { [string]$_.author -eq $Name } | Select-Object -First $N)
    if ($items.Count -eq 0) { return $null }
    $out = foreach ($v in $items) {
        [pscustomobject]@{
            bvid    = [string]$v.bvid
            title   = Clean-Title ([string]$v.title)
            created = [long]$v.pubdate
            play    = [long]$v.play
            author  = [string]$v.author
        }
    }
    return @($out)
}
function Query-Space([string]$Mid, [int]$N) {
    $q = Get-SignedQuery @{ mid = $Mid; pn = 1; ps = $N; order = 'pubdate' } $mixin
    $url = 'https://api.bilibili.com/x/space/wbi/arc/search?' + $q
    $r = Invoke-JsonGet $url -Retry 1
    if ($null -eq $r -or $r.code -ne 0) { return $null }
    $items = @($r.data.list.vlist | Select-Object -First $N)
    if ($items.Count -eq 0) { return $null }
    $out = foreach ($v in $items) {
        [pscustomobject]@{
            bvid    = [string]$v.bvid
            title   = Clean-Title ([string]$v.title)
            created = [long]$v.created
            play    = [long]$v.play
            author  = [string]$v.author
        }
    }
    return @($out)
}

Write-Host '[2/3] query UPs'
$rows = New-Object System.Collections.ArrayList
$skipped = New-Object System.Collections.ArrayList
foreach ($t in $targets) {
    $pfxList = @()
    if ($t.PSObject.Properties['prefixes'] -and $t.prefixes) { $pfxList = @($t.prefixes) }
    $prog.current = [string]$t.mid
    Write-UpProgress $prog
    if ($t.mid -notmatch '^\d+$') { [void]$skipped.Add($t.mid + ' (bad mid)'); $prog.done++; $prog.errors = @($skipped); Write-UpProgress $prog; continue }
    Start-Sleep -Milliseconds $DelayMs
    $items = $null
    $via = ''
    if ($t.name) {
        try { $items = Query-Search $t.name $PerUp; if ($items) { $via = 'search' } } catch { }
    }
    if (-not $items) {
        try { $items = Query-Space $t.mid $PerUp; if ($items) { $via = 'space' } } catch { }
    }
    if (-not $items) { [void]$skipped.Add($t.mid + ' (both failed)'); $prog.done++; $prog.errors = @($skipped); Write-UpProgress $prog; continue }

    $prev = $null
    if ($state.ContainsKey($t.mid)) { $prev = $state[$t.mid] }
    $seen = @()
    if ($prev -and $prev.seen) { $seen = @($prev.seen) }
    $newCount = 0
    foreach ($v in $items) {
        if (-not $v.bvid) { continue }
        $isKnown = ($seen -contains $v.bvid)
        # A title only counts as a wanted update when it matches one of the
        # configured prefixes. No prefixes means "everything".
        $hit = ($pfxList.Count -eq 0)
        if (-not $hit) {
            foreach ($pfx in $pfxList) {
                if ($v.title.IndexOf([string]$pfx, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { $hit = $true; break }
            }
        }
        if (-not $isKnown -and $hit) { $newCount++ }
        [void]$rows.Add([pscustomobject]@{
            mid      = [long]$t.mid
            up       = $(if ($v.author) { $v.author } else { $t.name })
            bvid     = $v.bvid
            title    = $v.title
            created  = $v.created
            play     = $v.play
            isNew    = (-not $isKnown)
            filtered = (-not $hit)
        })
    }
    $merged = @($items | ForEach-Object { $_.bvid }) + $seen | Select-Object -Unique
    $merged = @($merged | Select-Object -First 30)
    $top = $items[0]
    $state[$t.mid] = [pscustomobject]@{
        lastBvid    = [string]$top.bvid
        lastCreated = [long]$top.created
        lastTitle   = [string]$top.title
        up          = $(if ($top.author) { [string]$top.author } else { $t.name })
        seen        = $merged
        checkedAt   = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    }
    $prog.done++
    $prog.newCount = $prog.newCount + $newCount
    $prog.current = ''
    Write-UpProgress $prog
    Write-Host ("      " + $t.mid + " [" + $via + "] -> " + $items.Count + " videos, new " + $newCount)
}

$newRows = @($rows | Where-Object { $_.isNew })
$newHits = @($newRows | Where-Object { -not $_.filtered })
Write-Host '[3/3] write'
Write-Host ("      new=" + $newHits.Count + " filteredNew=" + ($newRows.Count - $newHits.Count) + " skipped=" + $skipped.Count)

if (-not $DryRun) {
    if ($newRows.Count -gt 0) {
        $jsonl = Join-Path $OutDir 'updates.jsonl'
        $sb = New-Object System.Text.StringBuilder
        foreach ($row in $newRows) {
            $line = [pscustomobject]@{
                time     = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                mid      = $row.mid
                up       = $row.up
                bvid     = $row.bvid
                title    = $row.title
                created  = $row.created
                play     = $row.play
                filtered = [bool]$row.filtered
                url      = ('https://www.bilibili.com/video/' + $row.bvid)
            } | ConvertTo-Json -Compress
            [void]$sb.AppendLine($line)
        }
        [System.IO.File]::AppendAllText($jsonl, $sb.ToString(), $script:OutEncoding)
        Write-Host ("      appended " + $newRows.Count + " -> " + $jsonl)
    }
    $stateOut = $state | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($statePath, $stateOut, $script:OutEncoding)
    $run = [pscustomobject]@{
        at      = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        checked = $targets.Count
        new     = $newHits.Count
        skipped = @($skipped)
        rows    = @($newHits | ForEach-Object { [pscustomobject]@{ bvid = $_.bvid; up = $_.up; title = $_.title } })
    }
    [System.IO.File]::WriteAllText((Join-Path $OutDir 'last-run.json'), ($run | ConvertTo-Json -Depth 6), $script:OutEncoding)
}

$prog.running = $false
$prog.done = $targets.Count
$prog.current = ''
$prog.newCount = $newHits.Count
$prog.errors = @($skipped)
$prog.finishedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
Write-UpProgress $prog

if ($newRows.Count -gt 0) {
    Write-Host ''
    Write-Host 'NEW:'
    foreach ($row in $newRows) {
        $mark = ''
        if ($row.filtered) { $mark = ' [filtered]' }
        Write-Host ("  " + $row.up + " | " + $row.title + " | " + $row.bvid + $mark)
    }
}
if ($skipped.Count -gt 0) {
    Write-Host ''
    Write-Host 'SKIPPED:'
    foreach ($s in $skipped) { Write-Host ("  " + $s) }
}
