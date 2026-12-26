#requires -version 5.1
<#
  settings-server.ps1 - a tiny loopback-only HTTP server behind the tray
  "Features & settings" entry.

    GET  /                settings.html
    GET  /api/config      { schema, config }              (fast, no cache)
    GET  /api/tasks       { tasks }                       (5 s cache)
    GET  /api/history     { days }                        (60 s cache)
    GET  /api/preset?id=  runs a whitelisted read-only preset.ps1 preset (slow)
    POST /api/save        { key, value } -> save one item
    POST /api/apply       re-register scheduled tasks from config.json

  Design rules:
    - binds 127.0.0.1 only, random port, one-shot token in the URL
    - no external requests, no credentials, reads/writes config.json only
    - IdleMinutes > 0: exits on its own after IdleMinutes without a request
    - IdleMinutes 0: no idle exit (used by the tray, which passes -ParentPid and
      keeps the server alive for exactly as long as the tray process runs)
    - saved items are validated against settings.schema.json before writing
    - ASCII-only on purpose: Windows PowerShell 5.1 decodes BOM-less .ps1 as
      GBK, one non-ASCII byte here would break parsing. User-facing text lives
      in settings.html / settings.schema.json / config.json.

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\settings-server.ps1
    ... -NoBrowser
#>
[CmdletBinding()]
param(
    [int]$Port = 47650,
    [int]$IdleMinutes = 30,
    [int]$ParentPid = 0,
    [switch]$NoBrowser,
    [string]$Section = ''
)

$ErrorActionPreference = 'Stop'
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
$CfgFile = Join-Path $Root 'config.json'
$SchemaFile = Join-Path $Root 'scripts\ui\settings.schema.json'
$HtmlFile = Join-Path $Root 'scripts\ui\settings.html'
$Utf8 = New-Object System.Text.UTF8Encoding($false)

foreach ($f in @($CfgFile, $SchemaFile, $HtmlFile)) {
    if (-not (Test-Path $f)) { Write-Host ('missing: ' + $f); exit 2 }
}

function Read-JsonFile {
    param([string]$Path)
    [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
}
function Write-JsonFile {
    param([string]$Path, $Obj)
    [System.IO.File]::WriteAllText($Path, ($Obj | ConvertTo-Json -Depth 12), $Utf8)
}
function Get-Prop {
    param($Obj, [string]$Path)
    $cur = $Obj
    foreach ($seg in $Path.Split('.')) {
        if ($null -eq $cur) { return $null }
        $p = $cur.PSObject.Properties[$seg]
        if (-not $p) { return $null }
        $cur = $p.Value
    }
    return $cur
}
function Set-Prop {
    param($Obj, [string]$Path, $Value)
    $segs = $Path.Split('.')
    $cur = $Obj
    for ($i = 0; $i -lt $segs.Length - 1; $i++) {
        $seg = $segs[$i]
        $next = $null
        if ($cur.PSObject.Properties[$seg]) { $next = $cur.$seg }
        if ($null -eq $next) {
            $next = New-Object psobject
            $cur | Add-Member -NotePropertyName $seg -NotePropertyValue $next -Force
        }
        $cur = $next
    }
    $last = $segs[-1]
    if ($cur.PSObject.Properties[$last]) { $cur.$last = $Value }
    else { $cur | Add-Member -NotePropertyName $last -NotePropertyValue $Value -Force }
}

$Cfg = Read-JsonFile $CfgFile
if (-not $Cfg -or -not $Cfg.DataRoot) { Write-Host 'config.json has no DataRoot'; exit 2 }
$DataRoot = [string]$Cfg.DataRoot
$LogDir = Join-Path $DataRoot ([string]$Cfg.Dirs.Log)
$MasterFile = '收藏总表.jsonl'
if ($Cfg.Text -and $Cfg.Text.masterFile) { $MasterFile = [string]$Cfg.Text.masterFile }
$DirFav = Join-Path $DataRoot ([string]$Cfg.Dirs.Fav)
$CoverDir = Join-Path $DataRoot ([string]$Cfg.Dirs.Cover)
$HdCoverDir = Join-Path $DataRoot $(if ($Cfg.Dirs.HdCover) { [string]$Cfg.Dirs.HdCover } else { 'covers-hd' })
$ShareDir = Join-Path $DataRoot $(if ($Cfg.Dirs.Share) { [string]$Cfg.Dirs.Share } else { 'share' })
$DirDetail = Join-Path $DataRoot $(if ($Cfg.Dirs.Detail) { [string]$Cfg.Dirs.Detail } else { 'details' })
$DetailFile = Join-Path $DirDetail 'details.jsonl'

$Schema = Read-JsonFile $SchemaFile
# Distribution mode: hide local-enhanced sections (watch / tools).
$distMode = $false
if ($Cfg.PSObject.Properties.Name -contains 'DistributionMode') { $distMode = [bool]$Cfg.DistributionMode }
if ($distMode -and $Schema -and $Schema.sections) {
    $Schema.sections = @($Schema.sections | Where-Object { $_.id -ne 'watch' -and $_.id -ne 'tools' })
}
$SchemaItems = @{}
foreach ($sec in @($Schema.sections)) {
    foreach ($g in @($sec.groups)) {
        foreach ($it in @($g.items)) {
            if ($it.key) { $SchemaItems[[string]$it.key] = $it }
        }
    }
}

$TaskDefs = @(
    @{ name = 'DSH-BiliHistory';  label = 'History';       mode = 'history'; key = 'Automation.History' }
    @{ name = 'DSH-BiliDynamic';  label = 'Dynamic';       mode = 'dynamic'; key = 'Automation.Dynamic' }
    @{ name = 'DSH-BiliFavQuick'; label = 'FavQuick';      mode = 'favq';    key = 'Automation.FavQuick' }
    @{ name = 'DSH-BiliBackup';   label = 'Backup';        mode = 'backup';  key = 'Automation.Backup' }
    @{ name = 'DSH-BiliWatchUps'; label = 'WatchUps';      mode = 'watchups'; key = 'Automation.WatchUps' }
)

$script:Cache = @{ tasks = $null; tasksAt = [datetime]::MinValue; history = $null; historyAt = [datetime]::MinValue; deleted = $null; deletedAt = [datetime]::MinValue; deletedKey = ''; covers = $null; coversAt = [datetime]::MinValue; watch = $null; watchAt = [datetime]::MinValue }

function Read-LinesShared {
    param([string]$Path)
    $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
    try {
        while ($null -ne ($line = $sr.ReadLine())) { $line }
    } finally {
        $sr.Dispose()
        $fs.Dispose()
    }
}

function Get-DeletedItems {
    # Favourites that the collection run has confirmed as gone: the master table
    # keeps invalid = true plus invalid_since = when the collector first recorded
    # it invalid. Days = 0 means all time; a window filters on that recorded time
    # for EVERY invalid row, including rows whose true removal time is unknown.
    # (invalid_known only says whether invalid_since is a trustworthy approximation
    # of removal time: last healthy sighting <= 48 h before detection. Hiding
    # unknown-time rows from windows made fresh detections look like no update.)
    param([int]$Days = 30, [int]$Limit = 5000)
    $master = Join-Path $DirFav $MasterFile
    if (-not (Test-Path $master)) { return [pscustomobject]@{ total = 0; unknown = 0; items = @(); days = $Days } }
    $cutoff = ''
    $isAll = ($Days -le 0)
    if (-not $isAll) { $cutoff = (Get-Date).AddDays(-$Days).ToString('yyyy-MM-dd HH:mm:ss') }
    # Detail snapshots carry the tag names fetched while the video was still up.
    # Joining them here is free and keeps the deleted list informative.
    $detailMap = @{}
    if (Test-Path $DetailFile) {
        foreach ($line in (Read-LinesShared $DetailFile)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $d = $null
            try { $d = $line | ConvertFrom-Json } catch { continue }
            if ($d.bvid) { $detailMap[[string]$d.bvid] = $d }
        }
    }
    $items = New-Object System.Collections.ArrayList
    $total = 0
    $unknown = 0
    foreach ($line in (Read-LinesShared $master)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $o = $null
        try { $o = $line | ConvertFrom-Json } catch { continue }
        if ($o.invalid -ne $true) { continue }
        $since = [string]$o.invalid_since
        $known = ($o.invalid_known -eq $true)
        if (-not $isAll) {
            # No recorded timestamp cannot be placed in a time window; it still
            # appears under all-time. Otherwise time windows use the recorded
            # invalid_since (discovery time), with known=false shown as such.
            if (-not $since -or ($cutoff -and $since -lt $cutoff)) { continue }
        }
        $total++
        if (-not $known) { $unknown++ }
        if ($items.Count -ge $Limit) { continue }
        $bvid = [string]$o.bvid
        $tagsVal = @()
        if ($bvid -and $detailMap.ContainsKey($bvid)) {
            $dt = $detailMap[$bvid]
            if ($dt.PSObject.Properties['tags']) {
                $tagsVal = @($dt.tags | ForEach-Object { [string]$_ } | Where-Object { $_ })
            }
        }
        $folderId = [string]$o.folder_id
        $coverRel = ''
        $cands = @((Join-Path $CoverDir ($bvid + '.jpg')))
        if ($folderId) { $cands = @((Join-Path $CoverDir (Join-Path $folderId ($bvid + '.jpg'))), (Join-Path $CoverDir ($bvid + '.jpg'))) }
        foreach ($cand in $cands) {
            if (Test-Path -LiteralPath $cand) {
                if ($folderId) { $coverRel = '/cover/' + $folderId + '/' + $bvid + '.jpg' }
                else { $coverRel = '/cover/' + $bvid + '.jpg' }
                break
            }
        }
        [void]$items.Add([pscustomobject]@{
            bvid         = $bvid
            title        = [string]$o.title
            up           = [string]$o.upper
            upperMid     = $(if ($null -ne $o.upper_mid) { [int64]$o.upper_mid } else { [int64]0 })
            folder       = [string]$o.folder
            invalidSince = $since
            favTime      = $(if ($null -ne $o.fav_time) { [int64]$o.fav_time } else { [int64]0 })
            play         = $(if ($null -ne $o.play) { [int64]$o.play } else { [int64]0 })
            danmaku      = $(if ($null -ne $o.danmaku) { [int64]$o.danmaku } else { [int64]0 })
            favCount     = $(if ($null -ne $o.fav_count) { [int64]$o.fav_count } else { [int64]0 })
            duration     = $(if ($null -ne $o.duration) { [int64]$o.duration } else { [int64]0 })
            cover        = $coverRel
            tags         = $tagsVal
            known        = $known
        })
    }
    $sorted = @($items | Sort-Object { $_.invalidSince } -Descending)
    return [pscustomobject]@{ total = $total; unknown = $unknown; items = $sorted; days = $Days }
}

function Get-DeletedItemsCached {
    param([int]$Days = 30)
    $key = [string]$Days
    if ($script:Cache.deleted -and $script:Cache.deletedKey -eq $key -and ((Get-Date) - $script:Cache.deletedAt).TotalSeconds -lt 60) { return $script:Cache.deleted }
    $script:Cache.deleted = Get-DeletedItems -Days $Days -Limit 5000
    $script:Cache.deletedKey = $key
    $script:Cache.deletedAt = Get-Date
    return $script:Cache.deleted
}

function Get-TaskStates {
    $out = @()
    foreach ($t in $TaskDefs) {
        $st = Get-ScheduledTask -TaskName $t.name -ErrorAction SilentlyContinue
        $info = $null
        if ($st) { $info = Get-ScheduledTaskInfo -TaskName $t.name -ErrorAction SilentlyContinue }
        $last = ''
        $next = ''
        $result = $null
        $stateName = ''
        if ($info) {
            if ($info.LastRunTime -and $info.LastRunTime.Year -gt 1999) { $last = $info.LastRunTime.ToString('yyyy-MM-dd HH:mm') }
            if ($info.NextRunTime -and $info.NextRunTime.Year -gt 1999) { $next = $info.NextRunTime.ToString('yyyy-MM-dd HH:mm') }
            $result = $info.LastTaskResult
        }
        # 2026-12-01: the tray owns the schedule. An OS task that is Disabled
        # while Automation says "scheduled" is the normal state now, not an
        # error: show "tray" and the next run the tray would pick.
        if ($st -and [string]$st.State -eq 'Disabled' -and ((Get-Prop $Cfg $t.key) -eq 'scheduled')) {
            $stateName = 'tray'
            $schedKey = 'Schedule.' + ($t.key -replace '^Automation\.', '')
            $sched = [string](Get-Prop $Cfg $schedKey)
            if ($sched -match '^\s*(\d{1,2}):(\d{2})\s*$') {
                $nextAt = (Get-Date).Date.AddHours([int]$Matches[1]).AddMinutes([int]$Matches[2])
                $weekly = ($t.name -eq 'DSH-BiliBackup' -or $t.name -eq 'DSH-BiliFollows' -or $t.name -eq 'DSH-BiliCold')
                if ($weekly) {
                    while (($nextAt.DayOfWeek -ne [System.DayOfWeek]::Sunday) -or ($nextAt -le (Get-Date))) { $nextAt = $nextAt.AddDays(1) }
                } elseif ($nextAt -le (Get-Date)) {
                    $nextAt = $nextAt.AddDays(1)
                }
                $next = $nextAt.ToString('yyyy-MM-dd HH:mm')
            }
        }
        $out += [pscustomobject]@{
            name       = $t.name
            label      = $t.label
            mode       = $t.mode
            key        = $t.key
            installed  = [bool]$st
            state      = $(if ($stateName) { $stateName } elseif ($st) { [string]$st.State } else { 'missing' })
            lastRun    = $last
            lastResult = $result
            nextRun    = $next
            enabled    = ((Get-Prop $Cfg $t.key) -eq 'scheduled')
        }
    }
    $out
}
function Get-TaskStatesCached {
    if ($script:Cache.tasks -and ((Get-Date) - $script:Cache.tasksAt).TotalSeconds -lt 5) { return $script:Cache.tasks }
    $script:Cache.tasks = @(Get-TaskStates)
    $script:Cache.tasksAt = Get-Date
    return $script:Cache.tasks
}

function Get-DailyHistory {
    param([int]$Days = 30)
    if (-not (Test-Path $LogDir)) { return @() }
    $cut = (Get-Date).Date.AddDays(-$Days)
    $byDay = @{}
    foreach ($f in @(Get-ChildItem $LogDir -File -Filter 'collect-*.log' -ErrorAction SilentlyContinue)) {
        if ($f.Name -notmatch '^collect-(\d{8})-') { continue }
        try { $d = [datetime]::ParseExact($matches[1], 'yyyyMMdd', $null) } catch { continue }
        if ($d -lt $cut) { continue }
        $key = $d.ToString('yyyy-MM-dd')
        if (-not $byDay.ContainsKey($key)) {
            $byDay[$key] = [pscustomobject]@{ date = $key; runs = 0; ok = 0; fail = 0; added = 0 }
        }
        $txt = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
        $byDay[$key].runs++
        if ($txt -match '=== (done|fav done|dynamic done)') { $byDay[$key].ok++ }
        elseif ($txt -match '\[ERROR\]|\[FATAL\]') { $byDay[$key].fail++ }
        foreach ($m in [regex]::Matches($txt, 'appended (\d+) record')) { $byDay[$key].added += [int]$m.Groups[1].Value }
        foreach ($m in [regex]::Matches($txt, 'master written: \d+ favorite\(s\) total, (\d+) new')) { $byDay[$key].added += [int]$m.Groups[1].Value }
    }
    @($byDay.Values | Sort-Object date -Descending)
}
function Get-DailyHistoryCached {
    if ($script:Cache.history -and ((Get-Date) - $script:Cache.historyAt).TotalSeconds -lt 60) { return $script:Cache.history }
    $script:Cache.history = @(Get-DailyHistory 30)
    $script:Cache.historyAt = Get-Date
    return $script:Cache.history
}

function Get-FavFolderRows {
    # order=api re-sorts by Bilibili's own folder order (folder-order.json),
    # ignoring the drag plan; the default keeps the plan first.
    param([string]$Order = 'plan')
    # The folder list lives in the archive, not in config.json: every
    # <folder>.md header carries "# <real name>" plus a summary line with the
    # item/invalid counts. The plan (order + level) comes from config.
    $rows = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $DirFav)) { return @() }
    # ASCII-only file: build the two CJK summary labels from code points so
    # Windows PowerShell 5.1 (GBK decoding for BOM-less scripts) stays happy.
    $reItems = ([string][char]0x6761 + [char]0x76EE) + '[\uFF1A:]\s*(\d+)'
    $reInvalid = ([string][char]0x5931 + [char]0x6548) + '[\uFF1A:]\s*(\d+)'
    $plan = @()
    if ($Cfg.PSObject.Properties['FavFolderPlan'] -and $Cfg.FavFolderPlan) { $plan = @($Cfg.FavFolderPlan) }
    $files = @(Get-ChildItem -LiteralPath $DirFav -Filter '*.md' -File -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        $name = ''
        $count = 0
        $invalid = 0
        try {
            $head = @([System.IO.File]::ReadLines($f.FullName, [System.Text.Encoding]::UTF8) | Select-Object -First 6)
            foreach ($ln in $head) {
                if (-not $name -and $ln -match '^#\s+(.+)$') { $name = $Matches[1].Trim() }
                if ($ln -match $reItems) { $count = [int]$Matches[1] }
                if ($ln -match $reInvalid) { $invalid = [int]$Matches[1] }
            }
        } catch { }
        if (-not $name) { $name = [System.IO.Path]::GetFileNameWithoutExtension($f.Name) }
        [void]$rows.Add([pscustomobject]@{ name = $name; count = $count; invalid = $invalid })
    }
    # Order: plan entries first, then the API order the collector saved (the
    # user's own folder order), then the rest by count.
    $apiOrder = @()
    $orderPath = Join-Path $DirFav 'folder-order.json'
    if (Test-Path -LiteralPath $orderPath) {
        try {
            # PS 5.1: piping ReadAllText into ConvertFrom-Json keeps a top-level
            # JSON array as one object, so enumerate the parsed value directly.
            $txt = [System.IO.File]::ReadAllText($orderPath, [System.Text.Encoding]::UTF8)
            foreach ($n in (ConvertFrom-Json -InputObject $txt)) { if ($n) { $apiOrder += [string]$n } }
        } catch { }
    }
    $ordered = New-Object System.Collections.ArrayList
    $added = @{}
    if ($Order -ne 'api') {
        foreach ($e in $plan) {
            $n = [string]$e.name
            if (-not $n) { continue }
            $hit = @($rows | Where-Object { $_.name -eq $n }) | Select-Object -First 1
            if ($hit) { [void]$ordered.Add($hit); $added[$n] = $true }
        }
    }
    foreach ($n in @($apiOrder)) {
        $nm = [string]$n
        if (-not $nm -or $added.ContainsKey($nm)) { continue }
        $hit = @($rows | Where-Object { $_.name -eq $nm }) | Select-Object -First 1
        if ($hit) { [void]$ordered.Add($hit); $added[$nm] = $true }
    }
    foreach ($r in @($rows | Sort-Object -Property @{ Expression = { $_.count }; Descending = $true })) {
        if (-not $added.ContainsKey([string]$r.name)) { [void]$ordered.Add($r); $added[[string]$r.name] = $true }
    }
    $out = @()
    foreach ($r in $ordered) {
        $lv = 'full'
        $pe = @($plan | Where-Object { [string]$_.name -eq $r.name }) | Select-Object -First 1
        if ($pe -and ([string]$pe.level -in @('full', 'daily', 'skip'))) { $lv = [string]$pe.level }
        $out += [pscustomobject]@{ name = $r.name; count = $r.count; invalid = $r.invalid; level = $lv }
    }
    return $out
}

function Test-SettingValue {
    param([string]$Key, $Val)
    $item = $SchemaItems[$Key]
    if (-not $item) { return 'unknown setting' }
    switch ([string]$item.type) {
        'automation' {
            if ($Val -notin @('scheduled', 'manual')) { return 'must be scheduled or manual' }
        }
        'bool' {
            if ($Val -isnot [bool]) { return 'must be true or false' }
        }
        'int' {
            $n = 0L
            if (-not [long]::TryParse([string]$Val, [ref]$n)) { return 'must be a number' }
            if ($null -ne $item.min -and $n -lt [long]$item.min) { return ('minimum is ' + $item.min) }
            if ($null -ne $item.max -and $n -gt [long]$item.max) { return ('maximum is ' + $item.max) }
        }
        'enum' {
            if ($Val -notin @($item.values)) { return ('must be one of: ' + (($item.values) -join ', ')) }
        }
        'time' {
            if ($Val -isnot [string] -or $Val -notmatch '^([01]\d|2[0-3]):[0-5]\d$') { return 'must be HH:mm (00:00-23:59)' }
        }
        'text' {
            if ($Val -isnot [string]) { return 'must be a string' }
            if ($Val.Length -gt 500) { return 'too long (max 500)' }
        }
        'list' {
            if ($Val -isnot [string]) { return 'must be a comma-separated string' }
            if ($Val.Length -gt 2000) { return 'too long (max 2000)' }
        }
        default { return 'unsupported type' }
    }
    return ''
}
function Convert-ForStore {
    param([string]$Key, $Val)
    $item = $SchemaItems[$Key]
    switch ([string]$item.type) {
        'int' { return [long]$Val }
        'list' {
            $parts = @($Val.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne '' })
            return $parts
        }
        default { return $Val }
    }
}

function Get-CoversStatus {
    $hdName = 'covers-hd'
    if ($Cfg.Dirs.PSObject.Properties['HdCover'] -and $Cfg.Dirs.HdCover) { $hdName = [string]$Cfg.Dirs.HdCover }
    $hd = Join-Path $DataRoot $hdName
    $have = 0; $bytes = [int64]0
    if (Test-Path $hd) {
        $items = @(Get-ChildItem $hd -Recurse -File -ErrorAction SilentlyContinue)
        $have = $items.Count
        $bytes = [int64](($items | Measure-Object Length -Sum).Sum)
    }
    $total = 0
    $master = Join-Path $DirFav $MasterFile
    if (Test-Path $master) {
        $fs = New-Object System.IO.FileStream($master, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        try { while ($null -ne $sr.ReadLine()) { $total++ } } finally { $sr.Dispose(); $fs.Dispose() }
    }
    $folders = @()
    foreach ($r in @(Get-FavFolderRows)) { $folders += [string]$r.name }
    # Latest saved HD covers, so the settings page can show a preview wall.
    $recent = @()
    if (Test-Path $hd) {
        $files = @(Get-ChildItem $hd -Recurse -File -Filter '*.jpg' -ErrorAction SilentlyContinue |
                   Sort-Object LastWriteTime -Descending | Select-Object -First 24)
        foreach ($f in $files) {
            $rel = $f.FullName.Substring($hd.Length).TrimStart('\', '/') -replace '\\', '/'
            $recent += [pscustomobject]@{
                bvid  = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
                url   = '/hd-cover/' + $rel
                bytes = [int64]$f.Length
                at    = $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
            }
        }
    }
    return [pscustomobject]@{ total = $total; have = $have; bytes = $bytes; folders = @($folders); recent = @($recent) }
}
function Get-CoversStatusCached {
    $now = Get-Date
    if ($script:Cache.covers -and (($now - $script:Cache.coversAt).TotalSeconds -lt 30)) { return $script:Cache.covers }
    $v = Get-CoversStatus
    $script:Cache.covers = $v
    $script:Cache.coversAt = $now
    return $v
}

function Get-WatchStates {
    $name = '评论监控'
    if ($Cfg.Dirs.PSObject.Properties['Watch'] -and $Cfg.Dirs.Watch) { $name = [string]$Cfg.Dirs.Watch }
    $dir = Join-Path $DataRoot $name
    $items = New-Object System.Collections.ArrayList
    if (Test-Path $dir) {
        foreach ($f in @(Get-ChildItem $dir -Recurse -Filter 'state.json' -File -ErrorAction SilentlyContinue)) {
            try {
                $st = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                # Recently vanished comments with their text, for the watch page.
                # The events file is the source of truth; state.json only keeps
                # counters, so the body has to come from events.jsonl.
                $gone = New-Object System.Collections.ArrayList
                $goneBy = @{}
                $goneOrder = New-Object System.Collections.ArrayList
                $ev = Join-Path $f.DirectoryName 'events.jsonl'
                if (Test-Path $ev) {
                    $lines = @(Get-Content $ev -Encoding UTF8 -Tail 400 -ErrorAction SilentlyContinue)
                    foreach ($ln in $lines) {
                        if ($ln -notmatch '"kind"\s*:\s*"(confirmed|suspect-gone)"') { continue }
                        try {
                            $o = $ln | ConvertFrom-Json
                            $k = [string]$o.rpid
                            if (-not $k) { $k = [string]$o.uname + '|' + [string]$o.msg }
                            if (-not $goneBy.ContainsKey($k)) { [void]$goneOrder.Add($k) }
                            $goneBy[$k] = [pscustomobject]@{ ts = [string]$o.ts; kind = [string]$o.kind; uname = [string]$o.uname; msg = [string]$o.msg; rpid = [string]$o.rpid }
                        } catch { }
                    }
                }
                foreach ($k in $goneOrder) { [void]$gone.Add($goneBy[$k]) }
                $last = @($gone)
                if ($last.Count -gt 10) { $last = @($last[($last.Count - 10)..($last.Count - 1)]) }
                $st | Add-Member -NotePropertyName goneItems -NotePropertyValue $last -Force
                [void]$items.Add($st)
            } catch { }
        }
    }
    return @($items)
}
function Get-WatchStatesCached {
    $now = Get-Date
    if ($null -ne $script:Cache.watch -and (($now - $script:Cache.watchAt).TotalSeconds -lt 5)) { return $script:Cache.watch }
    $v = @(Get-WatchStates)
    $script:Cache.watch = $v
    $script:Cache.watchAt = $now
    return $v
}

# ---- UP tracker -------------------------------------------------------------
# Files live in <DataRoot>\<Dirs.WatchUp> and are maintained by watch-ups.ps1:
#   state.json / updates.jsonl / last-run.json / progress.json
function Get-UpDir {
    $name = 'UP动态'
    if ($Cfg.Dirs -and $Cfg.Dirs.PSObject.Properties['WatchUp'] -and $Cfg.Dirs.WatchUp) { $name = [string]$Cfg.Dirs.WatchUp }
    return (Join-Path $DataRoot $name)
}
function Read-UpJson([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try { return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { return $null }
}
function Get-UpFeedLines([int]$Max) {
    $file = Join-Path (Get-UpDir) 'updates.jsonl'
    if ($Max -lt 1) { $Max = 20 }
    if (-not (Test-Path -LiteralPath $file)) { return @() }
    try { return @(Get-Content -LiteralPath $file -Encoding UTF8 -Tail $Max -ErrorAction Stop) } catch { return @() }
}
function Test-UpPid([int]$ProcId) {
    if ($ProcId -le 0) { return $false }
    try { $p = Get-Process -Id $ProcId -ErrorAction Stop; return (-not $p.HasExited) } catch { return $false }
}
function Convert-UpInput($In) {
    if (-not $In) { return $null }
    $rawMid = ''
    if ($In.PSObject.Properties['mid']) { $rawMid = [string]$In.mid }
    if (-not $rawMid -and $In.PSObject.Properties['url']) { $rawMid = [string]$In.url }
    $mid = ''
    if ($rawMid -match 'space\.bilibili\.com/(\d+)') { $mid = $Matches[1] }
    elseif ($rawMid.Trim() -match '^(\d+)$') { $mid = $Matches[1] }
    if (-not $mid -or $mid.Length -gt 20) { return $null }
    $name = ''
    if ($In.PSObject.Properties['name']) { $name = ([string]$In.name).Trim() }
    $name = [regex]::Replace($name, '[\x00-\x1f]', '')
    if ($name.Length -gt 40) { $name = $name.Substring(0, 40) }
    $note = ''
    if ($In.PSObject.Properties['note']) { $note = ([string]$In.note).Trim() }
    if ($note.Length -gt 200) { $note = $note.Substring(0, 200) }
    $enabled = $true
    if ($In.PSObject.Properties['enabled']) { $enabled = ($In.enabled -ne $false) }
    $pfx = New-Object System.Collections.ArrayList
    if ($In.PSObject.Properties['prefixes']) {
        $raw = $In.prefixes
        if ($raw -is [string]) { $raw = @($raw -split ',') }
        foreach ($p in @($raw)) {
            $s = ([string]$p).Trim()
            if (-not $s) { continue }
            if ($s.Length -gt 60) { $s = $s.Substring(0, 60) }
            if ($pfx.Count -ge 20) { break }
            if (-not ($pfx -contains $s)) { [void]$pfx.Add($s) }
        }
    }
    return [pscustomobject]@{ mid = $mid; name = $name; prefixes = @($pfx); enabled = [bool]$enabled; note = $note }
}
function Get-UpList {
    $dir = Get-UpDir
    $state = Read-UpJson (Join-Path $dir 'state.json')
    $run = Read-UpJson (Join-Path $dir 'last-run.json')
    $feed = Get-UpFeedLines 300
    $lastOkByMid = @{}
    foreach ($ln in $feed) {
        try {
            $o = $ln | ConvertFrom-Json
            if ($o.filtered -eq $true) { continue }
            $lastOkByMid[[string]$o.mid] = [long]$o.time
        } catch { }
    }
    $skippedMids = @{}
    if ($run -and $run.PSObject.Properties['skipped'] -and $run.skipped) {
        foreach ($s in @($run.skipped)) {
            if (([string]$s) -match '^(\d+)') { $skippedMids[$Matches[1]] = [string]$s }
        }
    }
    $ups = New-Object System.Collections.ArrayList
    foreach ($w in @($Cfg.WatchUps)) {
        if (-not $w) { continue }
        $mid = [string]$w.mid
        if (-not $mid) { continue }
        $pfx = @()
        if ($w.PSObject.Properties['prefixes'] -and $w.prefixes) { $pfx = @($w.prefixes | ForEach-Object { [string]$_ }) }
        $st = $null
        if ($state -and $state.PSObject.Properties[$mid]) { $st = $state.$mid }
        $name = [string]$w.name
        if (-not $name -and $st -and $st.up) { $name = [string]$st.up }
        $last = $null
        if ($st -and $st.lastBvid) {
            $last = [pscustomobject]@{
                bvid    = [string]$st.lastBvid
                title   = [string]$st.lastTitle
                created = [long]$st.lastCreated
                url     = ('https://www.bilibili.com/video/' + [string]$st.lastBvid)
            }
        }
        $isNew = $false
        if ($st -and $st.checkedAt -and $lastOkByMid.ContainsKey($mid)) {
            $delta = [Math]::Abs([long]$lastOkByMid[$mid] - [long]$st.checkedAt)
            if ($delta -le 3) { $isNew = $true }
        }
        $note = ''
        if ($w.PSObject.Properties['note']) { $note = [string]$w.note }
        $enabled = ($w.enabled -ne $false)
        $checkedAt = 0
        if ($st -and $st.checkedAt) { $checkedAt = [long]$st.checkedAt }
        [void]$ups.Add([pscustomobject]@{
            mid       = $mid
            name      = $name
            prefixes  = @($pfx)
            enabled   = $enabled
            note      = $note
            last      = $last
            isNew     = $isNew
            checkedAt = $checkedAt
            error     = $(if ($skippedMids.ContainsKey($mid)) { [string]$skippedMids[$mid] } else { '' })
        })
    }
    return @($ups)
}
function Get-UpCooldown {
    $run = Read-UpJson (Join-Path (Get-UpDir) 'last-run.json')
    if (-not $run -or -not $run.at) { return 0 }
    $d = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$run.at
    if ($d -lt 0) { return 60 }
    if ($d -lt 60) { return [int](60 - $d) }
    return 0
}

function Invoke-ApplyTasks {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $runner = Get-BiliScriptPath -Name 'register-task.ps1' -Root $Root
    & $ps -NoProfile -ExecutionPolicy Bypass -File $runner -Yes 2>&1 | Out-Null
    return $LASTEXITCODE
}

function Send-Binary {
    param($Stream, [string]$Type, [byte[]]$Bytes)
    $head = 'HTTP/1.1 200 OK' + "`r`n" +
            'Content-Type: ' + $Type + "`r`n" +
            'Content-Length: ' + $Bytes.Length + "`r`n" +
            'Connection: close' + "`r`n" +
            'Cache-Control: max-age=3600' + "`r`n" + "`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
    $Stream.Write($hb, 0, $hb.Length)
    $Stream.Write($Bytes, 0, $Bytes.Length)
    $Stream.Flush()
}

function Invoke-ToolScript {
    # Runs one of the tray's local scripts in a hidden child PowerShell and
    # returns its stdout/stderr plus the exit code (max 300 s).
    # -UseNewEnvironment avoids the Windows PowerShell 5.1 Start-Process bug
    # where an env block with cased duplicates (HTTPS_PROXY / https_proxy)
    # throws "keyword already added"; the tools only need the local filesystem.
    param([string]$ScriptPath, [string]$ExtraArgs = '')
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $inner = '"' + $ps + '" -NoProfile -ExecutionPolicy Bypass -File "' + $ScriptPath + '"'
        if ($ExtraArgs) { $inner = $inner + ' ' + $ExtraArgs }
        $argLine = '/d /s /c "' + $inner + ' > "' + $outFile + '" 2> "' + $errFile + '""'
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $cmdExe
        $psi.Arguments = $argLine
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        if (-not $proc.WaitForExit(300000)) {
            try { $proc.Kill() } catch { }
            return @{ exitCode = -1; output = 'timeout after 300s' }
        }
        $strictUtf8 = New-Object System.Text.UTF8Encoding($false, $true)
        $outText = ''
        $errText = ''
        try {
            $ob = [System.IO.File]::ReadAllBytes($outFile)
            if ($ob.Length -gt 0) {
                try { $outText = $strictUtf8.GetString($ob) } catch { $outText = [System.Text.Encoding]::Default.GetString($ob) }
            }
        } catch { }
        try {
            $eb = [System.IO.File]::ReadAllBytes($errFile)
            if ($eb.Length -gt 0) {
                try { $errText = $strictUtf8.GetString($eb) } catch { $errText = [System.Text.Encoding]::Default.GetString($eb) }
            }
        } catch { }
        $all = $outText
        if ($errText) { $all = $all + "`n[stderr]`n" + $errText }
        return @{ exitCode = $proc.ExitCode; output = $all.Trim() }
    } finally {
        try { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue } catch { }
        try { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue } catch { }
    }
}

function Send-Response {
    param($Stream, [int]$Code, [string]$Type, [string]$Body, [string]$SetCookie = '')
    $bytes = $Utf8.GetBytes($Body)
    $cookieLine = ''
    if ($SetCookie) { $cookieLine = 'Set-Cookie: ' + $SetCookie + "`r`n" }
    $head = 'HTTP/1.1 ' + $Code + ' OK' + "`r`n" +
            'Content-Type: ' + $Type + '; charset=utf-8' + "`r`n" +
            'Content-Length: ' + $bytes.Length + "`r`n" +
            'Connection: close' + "`r`n" +
            'Cache-Control: no-store' + "`r`n" +
            $cookieLine + "`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
    $Stream.Write($hb, 0, $hb.Length)
    if ($bytes.Length -gt 0) { $Stream.Write($bytes, 0, $bytes.Length) }
    $Stream.Flush()
}

function Send-Redirect {
    param($Stream, [string]$Location)
    $head = 'HTTP/1.1 302 Found' + "`r`n" +
            'Location: ' + $Location + "`r`n" +
            'Content-Length: 0' + "`r`n" +
            'Connection: close' + "`r`n" +
            'Cache-Control: no-store' + "`r`n" + "`r`n"
    $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
    $Stream.Write($hb, 0, $hb.Length)
    $Stream.Flush()
}

# ------------------------------------------------------------------ server --
$token = [guid]::NewGuid().ToString('N')
$listener = $null
if ($Port -gt 0) {
    try {
        $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
        $listener.Start()
    } catch {
        # Fixed port busy: if it is another settings server for this app, reuse
        # it by opening its /open entry; otherwise fall back to a random port.
        $existing = ''
        try { $existing = (Invoke-WebRequest -UseBasicParsing -Uri ('http://127.0.0.1:' + $Port + '/ping') -TimeoutSec 2).Content } catch { }
        if ($existing -match 'bili-impression-settings') {
            $openUrl = 'http://127.0.0.1:' + $Port + '/open'
            if ($Section) { $openUrl = $openUrl + '?section=' + [uri]::EscapeDataString($Section) }
            if (-not $NoBrowser) { try { Start-Process $openUrl } catch { } }
            exit 0
        }
        $listener = $null
        $Port = 0
    }
}
if ($null -eq $listener) {
    $listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
    $listener.Start()
}
$actualPort = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port
$url = 'http://127.0.0.1:' + $actualPort + '/?t=' + $token
if ($Section) { $url = $url + '#' + $Section }

$stateFile = Join-Path $Root 'settings-server.json'
[pscustomobject]@{
    pid   = $PID
    port  = $actualPort
    token = $token
    url   = $url
    started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    idleMinutes = $IdleMinutes
    parentPid = $ParentPid
} | ConvertTo-Json -Depth 3 | ForEach-Object { [System.IO.File]::WriteAllText($stateFile, $_, $Utf8) }

Write-Host ('settings server: ' + $url)
if (-not $NoBrowser) {
    try { Start-Process $url } catch { Write-Host ('could not open browser: ' + $_.Exception.Message) }
}

# IdleMinutes <= 0 disables the idle timeout. When started by the tray it is
# owned by that process: -ParentPid is checked every few seconds and the
# server stops as soon as the tray is gone (no orphan process, no manual quit).
$idleSeconds = 0
if ($IdleMinutes -gt 0) { $idleSeconds = $IdleMinutes * 60 }
$lastHit = Get-Date
$lastParentCheck = Get-Date

try {
    while ($true) {
        if ($idleSeconds -gt 0 -and ((Get-Date) - $lastHit).TotalSeconds -ge $idleSeconds) { break }
        if ($ParentPid -gt 0 -and ((Get-Date) - $lastParentCheck).TotalSeconds -ge 5) {
            $lastParentCheck = Get-Date
            if (-not (Get-Process -Id $ParentPid -ErrorAction SilentlyContinue)) { break }
        }
        if (-not $listener.Pending()) { Start-Sleep -Milliseconds 200; continue }
        $client = $listener.AcceptTcpClient()
        $client.ReceiveTimeout = 10000
        $stream = $client.GetStream()
        try {
            # Read the request as raw bytes. Headers are ASCII, but the JSON body
            # can contain non-ASCII text (favourite names, watermark), so the
            # body must be decoded as UTF-8, not with the header reader.
            $buffer = New-Object System.IO.MemoryStream
            $tmp = New-Object byte[] 8192
            $headerEnd = -1
            while ($headerEnd -lt 0) {
                $n = $stream.Read($tmp, 0, $tmp.Length)
                if ($n -le 0) { break }
                $buffer.Write($tmp, 0, $n)
                $arr = $buffer.ToArray()
                for ($bi = 0; $bi -le $arr.Length - 4; $bi++) {
                    if ($arr[$bi] -eq 13 -and $arr[$bi + 1] -eq 10 -and $arr[$bi + 2] -eq 13 -and $arr[$bi + 3] -eq 10) { $headerEnd = $bi; break }
                }
            }
            if ($headerEnd -lt 0) { $client.Close(); continue }
            $arr = $buffer.ToArray()
            $headText = [System.Text.Encoding]::ASCII.GetString($arr, 0, $headerEnd)
            $headLines = $headText -split "`r`n"
            $requestLine = $headLines[0]
            $headers = @{}
            foreach ($hl in ($headLines | Select-Object -Skip 1)) {
                if (-not $hl) { continue }
                $ci = $hl.IndexOf(':')
                if ($ci -gt 0) { $headers[$hl.Substring(0, $ci).Trim().ToLowerInvariant()] = $hl.Substring($ci + 1).Trim() }
            }
            $bodyStart = $headerEnd + 4
            $need = 0
            if ($headers.ContainsKey('content-length')) { $need = [int]$headers['content-length'] }
            $bodyLen = [Math]::Max(0, $arr.Length - $bodyStart)
            while ($bodyLen -lt $need) {
                $want = [Math]::Min($tmp.Length, $need - $bodyLen)
                $n = $stream.Read($tmp, 0, $want)
                if ($n -le 0) { break }
                $buffer.Write($tmp, 0, $n)
                $bodyLen += $n
            }
            $body = ''
            if ($bodyLen -gt 0) {
                $arr = $buffer.ToArray()
                $body = [System.Text.Encoding]::UTF8.GetString($arr, $bodyStart, $bodyLen)
            }

            $parts = $requestLine.Split(' ')
            $method = if ($parts.Length -ge 1) { $parts[0].ToUpperInvariant() } else { 'GET' }
            $target = if ($parts.Length -ge 2) { $parts[1] } else { '/' }
            $path = $target
            $qs = ''
            $queryToken = ''
            $q = $target.IndexOf('?')
            if ($q -ge 0) {
                $path = $target.Substring(0, $q)
                $qs = $target.Substring($q + 1)
                foreach ($kv in $qs.Split('&')) {
                    if ($kv -match '^t=(.+)$') { $queryToken = [uri]::UnescapeDataString($matches[1]) }
                }
            }
            # Host must be the loopback listener: a DNS-rebinding page arrives
            # with its own host name even though it resolves to 127.0.0.1.
            $hostHeader = ''
            if ($headers.ContainsKey('host')) { $hostHeader = [string]$headers['host'] }
            if ($hostHeader -and $hostHeader -notmatch '^(127\.0\.0\.1|localhost|\[::1\]):' + $actualPort + '$') {
                Send-Response $stream 403 'text/plain' 'forbidden host'
                $client.Close()
                continue
            }
            # Loopback-only public entries: /ping is identity, /open redirects to
            # the current tokenized URL. Neither changes local state.
            if ($method -eq 'GET' -and $path -eq '/ping') {
                Send-Response $stream 200 'application/json' '{"ok":true,"app":"bili-impression-settings"}'
                $client.Close()
                continue
            }
            if ($method -eq 'GET' -and $path -eq '/open') {
                $secName = 'overview'
                if ($qs -match '(?:^|&)section=([A-Za-z]+)') { $secName = $matches[1] }
                $allow = @('overview','collect','folders','tasks','card','deleted','extension','watch','ups','share','advanced','help','insights')
                if ($allow -notcontains $secName) { $secName = 'overview' }
                Send-Redirect $stream ('http://127.0.0.1:' + $actualPort + '/?t=' + $token + '#' + $secName)
                $client.Close()
                continue
            }
            $reqToken = $queryToken
            if (-not $reqToken -and $headers.ContainsKey('x-token')) { $reqToken = [string]$headers['x-token'] }
            # The page strips ?t= from the address bar after load; allow refresh
            # and later API calls through the session cookie set on the HTML response.
            if (-not $reqToken -and $headers.ContainsKey('cookie')) {
                $cookieHead = [string]$headers['cookie']
                if ($cookieHead -match '(?:^|;\s*)bsess=([0-9a-f]{32})') { $reqToken = $matches[1] }
            }
            if ($reqToken -ne $token) {
                Send-Response $stream 403 'text/plain' 'forbidden'
                $client.Close()
                continue
            }
            $lastHit = Get-Date

            if ($method -eq 'GET' -and ($path -eq '/' -or $path -eq '/index.html')) {
                Send-Response $stream 200 'text/html' ([System.IO.File]::ReadAllText($HtmlFile, [System.Text.Encoding]::UTF8)) ('bsess=' + $token + '; Path=/; HttpOnly; SameSite=Strict')
            }
            elseif ($method -eq 'GET' -and $path -match '^/cover/(?:([A-Za-z0-9_-]+)/)?([A-Za-z0-9_-]+)\.(jpg|png)$') {
                $sub = $matches[1]
                $fname = $matches[2] + '.' + $matches[3]
                $file = Join-Path $CoverDir $fname
                if ($sub) { $file = Join-Path (Join-Path $CoverDir $sub) $fname }
                if (Test-Path -LiteralPath $file) {
                    $ctype = 'image/jpeg'
                    if ($matches[3] -eq 'png') { $ctype = 'image/png' }
                    Send-Binary $stream $ctype ([System.IO.File]::ReadAllBytes($file))
                } else {
                    Send-Response $stream 404 'text/plain' 'not found'
                }
            }
            elseif ($method -eq 'GET' -and $path -match '^/hd-cover/(.+)$') {
                $rel = [uri]::UnescapeDataString($matches[1]).Replace('/', [System.IO.Path]::DirectorySeparatorChar)
                $file = [System.IO.Path]::GetFullPath((Join-Path $HdCoverDir $rel))
                $root = [System.IO.Path]::GetFullPath($HdCoverDir)
                if ($file.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $file)) {
                    Send-Binary $stream 'image/jpeg' ([System.IO.File]::ReadAllBytes($file))
                } else {
                    Send-Response $stream 404 'text/plain' 'not found'
                }
            }
            elseif ($distMode -and ($path -like '/api/watch*' -or $path -eq '/api/tool')) {
                # Distribution mode: local-enhanced APIs stay in code but are not reachable.
                Send-Response $stream 403 'application/json' '{"ok":false,"error":"disabled in distribution mode"}'
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/tool') {
                $tool = ''
                try { $reqObj = $body | ConvertFrom-Json; $tool = [string]$reqObj.name } catch { }
                $toolPaths = @{
                    'doctor' = (Get-BiliScriptPath -Name 'doctor.ps1' -Root $Root)
                    'report' = (Get-BiliScriptPath -Name 'report.ps1' -Root $Root)
                    'export-invalid' = (Join-Path $Root 'tools\export-fav-invalid.ps1')
                }
                $toolArgs = @{
                    'doctor' = ''
                    'report' = '-TopN 25'
                    'export-invalid' = ''
                }
                if (-not $toolPaths.ContainsKey($tool)) {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"unknown tool"}'
                } else {
                    $scriptPath = $toolPaths[$tool]
                    if (-not (Test-Path -LiteralPath $scriptPath)) {
                        Send-Response $stream 200 'application/json' '{"ok":false,"error":"script not found"}'
                    } else {
                        $res = Invoke-ToolScript -ScriptPath $scriptPath -ExtraArgs $toolArgs[$tool]
                        $payload = [pscustomobject]@{
                            ok = ($res.exitCode -eq 0)
                            tool = $tool
                            exitCode = $res.exitCode
                            output = [string]$res.output
                        }
                        Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 5)
                    }
                }
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/preset') {
                # Read-only Insights entry: runs one whitelisted preset.ps1
                # preset in a hidden child process and returns its JSON output.
                # No arguments from the request other than the whitelisted id.
                $presetId = ''
                if ($qs -match '(?:^|&)id=([^&]*)') { $presetId = [uri]::UnescapeDataString($matches[1]) }
                if ($presetId -notmatch '^[a-z0-9-]+$') { $presetId = '' }
                $presetAllow = @('fav-folder-audit','weekly-topics','up-profile','collection-audit','special-follow-seat','delayed-revisit')
                if ($presetAllow -notcontains $presetId) {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"unknown preset"}'
                } else {
                    $presetScript = Get-BiliScriptPath -Name 'preset.ps1' -Root $Root
                    if (-not (Test-Path -LiteralPath $presetScript)) {
                        Send-Response $stream 200 'application/json' '{"ok":false,"error":"script not found"}'
                    } else {
                        $presetRes = Invoke-ToolScript -ScriptPath $presetScript -ExtraArgs ('-Preset ' + $presetId + ' -Json')
                        $presetPayload = [pscustomobject]@{
                            ok = ($presetRes.exitCode -eq 0)
                            id = $presetId
                            exitCode = $presetRes.exitCode
                            output = [string]$presetRes.output
                        }
                        Send-Response $stream 200 'application/json' ($presetPayload | ConvertTo-Json -Depth 4)
                    }
                }
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/open-extension') {
                $extId = 'mmmmlaojoakhcpcndgkmeafpeklpcefp'
                $targets = @{
                    'options' = 'options.html#overview'
                    'tray' = 'options.html#tray'
                    'retention' = 'options.html#retention'
                    'export' = 'options.html#export'
                    'import' = 'options.html#import'
                    'logs' = 'options.html#logs'
                    'activity' = 'options.html#activity'
                    'archive' = 'archive.html'
                    'invalid' = 'archive.html#invalid'
                }
                $tgt = ''
                try { $reqObj = $body | ConvertFrom-Json; $tgt = [string]$reqObj.target } catch { }
                if (-not $targets.ContainsKey($tgt)) {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"unknown target"}'
                } else {
                    $extUrl = 'chrome-extension://' + $extId + '/' + $targets[$tgt]
                    $browser = ''
                    $cands = New-Object System.Collections.ArrayList
                    if ($env:ProgramFiles) {
                        [void]$cands.Add((Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'))
                        [void]$cands.Add((Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'))
                    }
                    $pf86 = [Environment]::GetEnvironmentVariable('ProgramFiles(x86)')
                    if ($pf86) {
                        [void]$cands.Add((Join-Path $pf86 'Google\Chrome\Application\chrome.exe'))
                        [void]$cands.Add((Join-Path $pf86 'Microsoft\Edge\Application\msedge.exe'))
                    }
                    if ($env:LOCALAPPDATA) {
                        [void]$cands.Add((Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe'))
                    }
                    foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { $browser = $c; break } }
                    if (-not $browser) {
                        Send-Response $stream 200 'application/json' '{"ok":false,"error":"no Chrome/Edge found; copy the address manually"}'
                    } else {
                        try {
                            Start-Process -FilePath $browser -ArgumentList @($extUrl) | Out-Null
                            Send-Response $stream 200 'application/json' ('{"ok":true,"target":"' + $tgt + '"}')
                        } catch {
                            Send-Response $stream 200 'application/json' '{"ok":false,"error":"browser launch failed"}'
                        }
                    }
                }
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/deleted') {
                $days = 30
                if ($qs) {
                    if ($qs -match '(?:^|&)range=(\w+)') {
                        switch ($matches[1]) {
                            '7d' { $days = 7 }
                            '30d' { $days = 30 }
                            '180d' { $days = 180 }
                            '365d' { $days = 365 }
                            'all' { $days = 0 }
                        }
                    }
                }
                $cached = Get-DeletedItemsCached -Days $days
                $payload = [pscustomobject]@{
                    total = $cached.total
                    unknown = $cached.unknown
                    days = $cached.days
                    items = @($cached.items)
                    tracked = 'favourites-video only'
                    note = 'Dynamics and articles have no deletion signal yet.'
                }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/config') {
                $payload = [pscustomobject]@{ schema = $Schema; config = $Cfg }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 12)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/ups') {
                $run = Read-UpJson (Join-Path (Get-UpDir) 'last-run.json')
                $lastRun = $null
                if ($run -and $run.at) {
                    $lastRun = [pscustomobject]@{
                        at      = [long]$run.at
                        checked = [int]$run.checked
                        new     = [int]$run.new
                        skipped = @($run.skipped)
                    }
                }
                $prog = Read-UpJson (Join-Path (Get-UpDir) 'progress.json')
                $payload = [pscustomobject]@{
                    ok       = $true
                    ups      = @(Get-UpList)
                    lastRun  = $lastRun
                    progress = $prog
                    cooldown = (Get-UpCooldown)
                }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 8)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/ups') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $action = ''
                if ($req -and $req.PSObject.Properties['action']) { $action = [string]$req.action }
                if ($action -notin @('add', 'remove', 'update')) {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid action"}'
                    $client.Close()
                    continue
                }
                $list = New-Object System.Collections.ArrayList
                foreach ($w in @($Cfg.WatchUps)) { if ($w) { [void]$list.Add($w) } }
                if ($action -eq 'add') {
                    $up = Convert-UpInput $req.up
                    if (-not $up) {
                        Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid mid"}'
                        $client.Close()
                        continue
                    }
                    $dup = $false
                    foreach ($w in $list) { if ([string]$w.mid -eq $up.mid) { $dup = $true } }
                    if ($dup) {
                        Send-Response $stream 409 'application/json' '{"ok":false,"error":"duplicate mid"}'
                        $client.Close()
                        continue
                    }
                    [void]$list.Add([pscustomobject]@{ mid = $up.mid; name = $up.name; prefixes = @($up.prefixes); enabled = [bool]$up.enabled; note = $up.note })
                }
                elseif ($action -eq 'remove') {
                    $mid = ''
                    if ($req.up -and $req.up.PSObject.Properties['mid']) { $mid = [string]$req.up.mid }
                    if (-not $mid -and $req.PSObject.Properties['mid']) { $mid = [string]$req.mid }
                    if ($mid -notmatch '^\d+$') {
                        Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid mid"}'
                        $client.Close()
                        continue
                    }
                    $kept = @($list | Where-Object { [string]$_.mid -ne $mid })
                    if ($kept.Count -eq $list.Count) {
                        Send-Response $stream 404 'application/json' '{"ok":false,"error":"not found"}'
                        $client.Close()
                        continue
                    }
                    $list = New-Object System.Collections.ArrayList
                    foreach ($w in $kept) { [void]$list.Add($w) }
                }
                else {
                    $up = Convert-UpInput $req.up
                    if (-not $up) {
                        Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid mid"}'
                        $client.Close()
                        continue
                    }
                    $found = $false
                    foreach ($w in $list) {
                        if ([string]$w.mid -eq $up.mid) {
                            Set-Prop $w 'name' $up.name
                            Set-Prop $w 'prefixes' @($up.prefixes)
                            Set-Prop $w 'enabled' ([bool]$up.enabled)
                            Set-Prop $w 'note' $up.note
                            $found = $true
                        }
                    }
                    if (-not $found) {
                        Send-Response $stream 404 'application/json' '{"ok":false,"error":"not found"}'
                        $client.Close()
                        continue
                    }
                }
                Set-Prop $Cfg 'WatchUps' @($list)
                Write-JsonFile $CfgFile $Cfg
                $payload = [pscustomobject]@{ ok = $true; ups = @(Get-UpList) }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 8)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/ups/check') {
                $dir = Get-UpDir
                if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
                $prog = Read-UpJson (Join-Path $dir 'progress.json')
                $busy = $false
                if ($prog -and $prog.running) {
                    if ((Test-UpPid ([int]$prog.pid)) -or (Test-UpPid ([int]$prog.startedPid))) { $busy = $true }
                }
                if ($busy) {
                    Send-Response $stream 409 'application/json' '{"ok":false,"error":"already running"}'
                    $client.Close()
                    continue
                }
                $wait = Get-UpCooldown
                if ($wait -gt 0) {
                    $resp = [pscustomobject]@{ ok = $false; error = 'cooldown'; wait = $wait }
                    Send-Response $stream 429 'application/json' ($resp | ConvertTo-Json -Depth 3)
                    $client.Close()
                    continue
                }
                $upsFile = Join-Path $Root 'ups.txt'
                $total = 0
                $inner = "& '" + (Get-BiliScriptPath -Name 'watch-ups.ps1' -Root $Root) + "'"
                foreach ($w in @($Cfg.WatchUps)) {
                    if ($w -and ($w.enabled -ne $false) -and [string]$w.mid) { $total++ }
                }
                if ($total -eq 0 -and (Test-Path -LiteralPath $upsFile)) {
                    $inner = $inner + " -MidsFile '" + $upsFile + "'"
                    $total = @(Get-Content -LiteralPath $upsFile -Encoding UTF8 | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith('#') }).Count
                }
                if ($total -eq 0) {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"no ups configured"}'
                    $client.Close()
                    continue
                }
                $progPath = Join-Path $dir 'progress.json'
                $inner = $inner + " -ProgressFile '" + $progPath + "'"
                $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                [pscustomobject]@{ running = $true; done = 0; total = $total; current = ''; newCount = 0; errors = @(); startedAt = $stamp; pid = 0 } | ConvertTo-Json -Depth 5 | ForEach-Object { [System.IO.File]::WriteAllText($progPath, $_, $Utf8) }
                # Launch via -Command, not -File. On this machine sockets opened
                # by a powershell.exe -File process are denied (WSAEACCES) while
                # the same script under -Command works; -EncodedCommand is also
                # rejected by the security software, so keep the command plain.
                $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $argLine = '-NoProfile -ExecutionPolicy Bypass -Command "' + $inner + '"'
                $proc = Start-Process -FilePath $ps -ArgumentList $argLine -WindowStyle Hidden -PassThru
                if ($proc) {
                    [pscustomobject]@{ running = $true; done = 0; total = $total; current = ''; newCount = 0; errors = @(); startedAt = $stamp; pid = $proc.Id } | ConvertTo-Json -Depth 5 | ForEach-Object { [System.IO.File]::WriteAllText($progPath, $_, $Utf8) }
                }
                $resp = [pscustomobject]@{ ok = $true; jobId = ([guid]::NewGuid().ToString('N')); total = $total }
                Send-Response $stream 200 'application/json' ($resp | ConvertTo-Json -Depth 3)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/ups/status') {
                $dir = Get-UpDir
                $prog = Read-UpJson (Join-Path $dir 'progress.json')
                $payload = [pscustomobject]@{
                    ok         = $true
                    running    = $false
                    done       = 0
                    total      = 0
                    current    = ''
                    newCount   = 0
                    errors     = @()
                    startedAt  = 0
                    finishedAt = 0
                    cooldown   = (Get-UpCooldown)
                }
                if ($prog) {
                    $running = $false
                    if ($prog.running) { $running = $true }
                    if ($running -and -not ((Test-UpPid ([int]$prog.pid)) -or (Test-UpPid ([int]$prog.startedPid)))) {
                        $running = $false
                        $prog.running = $false
                        try { [System.IO.File]::WriteAllText((Join-Path $dir 'progress.json'), ($prog | ConvertTo-Json -Depth 6), $Utf8) } catch { }
                    }
                    $payload.running = $running
                    if ($prog.done) { $payload.done = [int]$prog.done }
                    if ($prog.total) { $payload.total = [int]$prog.total }
                    if ($prog.current) { $payload.current = [string]$prog.current }
                    if ($prog.newCount) { $payload.newCount = [int]$prog.newCount }
                    if ($prog.PSObject.Properties['errors']) { $payload.errors = @($prog.errors) }
                    if ($prog.startedAt) { $payload.startedAt = [long]$prog.startedAt }
                    if ($prog.PSObject.Properties['finishedAt'] -and $prog.finishedAt) { $payload.finishedAt = [long]$prog.finishedAt }
                }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/ups/feed') {
                $n = 20
                if ($qs -and $qs -match '(?:^|&)n=(\d+)') { $n = [int]$Matches[1] }
                if ($n -lt 1) { $n = 1 }
                if ($n -gt 100) { $n = 100 }
                $lines = @(Get-UpFeedLines $n)
                $items = New-Object System.Collections.ArrayList
                for ($i = $lines.Count - 1; $i -ge 0; $i--) {
                    try { [void]$items.Add(($lines[$i] | ConvertFrom-Json)) } catch { }
                }
                $payload = [pscustomobject]@{ ok = $true; items = @($items) }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/tasks') {
                $payload = [pscustomobject]@{ tasks = @(Get-TaskStatesCached) }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 8)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/history') {
                $payload = [pscustomobject]@{ days = @(Get-DailyHistoryCached) }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/save') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $key = ''
                if ($req -and $req.PSObject.Properties['key']) { $key = [string]$req.key }
                $val = $null
                if ($req -and $req.PSObject.Properties['value']) { $val = $req.value }
                if (-not $key) {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"missing key"}'
                    $client.Close()
                    continue
                }
                $err = Test-SettingValue $key $val
                if ($err) {
                    $resp = [pscustomobject]@{ ok = $false; error = $err; key = $key }
                    Send-Response $stream 400 'application/json' ($resp | ConvertTo-Json -Depth 4)
                    $client.Close()
                    continue
                }
                $store = Convert-ForStore $key $val
                Set-Prop $Cfg $key $store
                Write-JsonFile $CfgFile $Cfg
                $resp = [pscustomobject]@{ ok = $true; key = $key; value = $store }
                Send-Response $stream 200 'application/json' ($resp | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/folders') {
                $order = 'plan'
                if ($qs -and $qs -match '(?:^|&)order=(\w+)') { $order = $matches[1] }
                $payload = [pscustomobject]@{
                    folders    = @(Get-FavFolderRows -Order $order)
                    levels     = @('full', 'daily', 'skip')
                    orderReady = (Test-Path -LiteralPath (Join-Path $DirFav 'folder-order.json'))
                }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/folders') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $plan = $null
                if ($req -and $req.PSObject.Properties['plan']) { $plan = @($req.plan) }
                if ($null -eq $plan) {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"missing plan"}'
                    $client.Close()
                    continue
                }
                $known = @{}
                foreach ($r in @(Get-FavFolderRows)) { $known[[string]$r.name] = $true }
                $clean = @()
                foreach ($e in $plan) {
                    $n = ''
                    if ($e -and $e.PSObject.Properties['name']) { $n = [string]$e.name }
                    $lv = 'full'
                    if ($e -and $e.PSObject.Properties['level']) { $lv = [string]$e.level }
                    if (-not $n -or -not $known.ContainsKey($n)) { continue }
                    if ($lv -notin @('full', 'daily', 'skip')) { $lv = 'full' }
                    $clean += [pscustomobject]@{ name = $n; level = $lv }
                }
                Set-Prop $Cfg 'FavFolderPlan' $clean
                Write-JsonFile $CfgFile $Cfg
                $resp = [pscustomobject]@{ ok = $true; plan = $clean }
                Send-Response $stream 200 'application/json' ($resp | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/watch/start') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $bv = ''; $interval = 5
                if ($req -and $req.PSObject.Properties['bvid']) { $bv = [string]$req.bvid }
                if ($bv -match '/video/(BV[0-9A-Za-z]+)') { $bv = $Matches[1] }
                if ($req -and $req.PSObject.Properties['intervalSec']) { $interval = [int]$req.intervalSec }
                if ($bv -notmatch '^BV[0-9A-Za-z]+$') {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid bvid"}'
                    $client.Close()
                    continue
                }
                if ($interval -lt 2) { $interval = 2 }
                $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $arg = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Get-BiliScriptPath -Name 'watch-comments.ps1' -Root $Root) + '" -Bvid ' + $bv + ' -IntervalSec ' + $interval
                Start-Process -FilePath $ps -ArgumentList $arg -WindowStyle Hidden | Out-Null
                $script:Cache.watch = $null
                Send-Response $stream 200 'application/json' '{"ok":true}'
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/watch/stop') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $bv = if ($req -and $req.PSObject.Properties['bvid']) { [string]$req.bvid } else { '' }
                if ($bv -match '/video/(BV[0-9A-Za-z]+)') { $bv = $Matches[1] }
                if ($bv -notmatch '^BV[0-9A-Za-z]+$') {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid bvid"}'
                    $client.Close()
                    continue
                }
                $watchName = '评论监控'
                if ($Cfg.Dirs.PSObject.Properties['Watch'] -and $Cfg.Dirs.Watch) { $watchName = [string]$Cfg.Dirs.Watch }
                $src = Join-Path (Join-Path $DataRoot $watchName) $bv
                if (-not (Test-Path -LiteralPath $src)) {
                    Send-Response $stream 404 'application/json' '{"ok":false,"error":"not found"}'
                    $client.Close()
                    continue
                }
                [System.IO.File]::WriteAllText((Join-Path $src 'stop.flag'), '1')
                Start-Sleep -Seconds 2
                $script:Cache.watch = $null
                Send-Response $stream 200 'application/json' '{"ok":true}'
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/watch/trash') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $bv = if ($req -and $req.bvid) { [string]$req.bvid } else { '' }
                if ($bv -notmatch '^BV[0-9A-Za-z]+$') {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid bvid"}'
                    $client.Close(); continue
                }
                $watchName = '评论监控'
                if ($Cfg.Dirs.PSObject.Properties['Watch'] -and $Cfg.Dirs.Watch) { $watchName = [string]$Cfg.Dirs.Watch }
                $src = Join-Path (Join-Path $DataRoot $watchName) $bv
                if (-not (Test-Path -LiteralPath $src)) {
                    Send-Response $stream 404 'application/json' '{"ok":false,"error":"not found"}'
                    $client.Close(); continue
                }
                $st = $null
                try { $st = [System.IO.File]::ReadAllText((Join-Path $src 'state.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
                if ($st -and $st.running) {
                    [System.IO.File]::WriteAllText((Join-Path $src 'stop.flag'), '1')
                    Start-Sleep -Seconds 2
                }
                $trash = Join-Path (Join-Path $DataRoot $watchName) '.trash'
                New-Item -ItemType Directory -Force -Path $trash | Out-Null
                $dest = Join-Path $trash ($bv + '-' + (Get-Date -Format 'yyyyMMdd-HHmmss'))
                Move-Item -LiteralPath $src -Destination $dest -Force
                $script:Cache.watch = $null
                Send-Response $stream 200 'application/json' '{"ok":true}'
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/watch/trash') {
                $watchName = '评论监控'
                if ($Cfg.Dirs.PSObject.Properties['Watch'] -and $Cfg.Dirs.Watch) { $watchName = [string]$Cfg.Dirs.Watch }
                $trash = Join-Path (Join-Path $DataRoot $watchName) '.trash'
                $names = @()
                if (Test-Path -LiteralPath $trash) { $names = @(Get-ChildItem -LiteralPath $trash -Directory | Select-Object -ExpandProperty Name) }
                $payload = [pscustomobject]@{ items = $names }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 3)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/watch/restore') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $name = if ($req -and $req.name) { [string]$req.name } else { '' }
                if ($name -notmatch '^BV[0-9A-Za-z]+-\d{8}-\d{6}$') {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid name"}'
                    $client.Close(); continue
                }
                $watchName = '评论监控'
                if ($Cfg.Dirs.PSObject.Properties['Watch'] -and $Cfg.Dirs.Watch) { $watchName = [string]$Cfg.Dirs.Watch }
                $trash = Join-Path (Join-Path $DataRoot $watchName) '.trash'
                $src = Join-Path $trash $name
                if (-not (Test-Path -LiteralPath $src)) {
                    Send-Response $stream 404 'application/json' '{"ok":false,"error":"not found"}'
                    $client.Close(); continue
                }
                $bv = ($name -split '-')[0]
                $dest = Join-Path (Join-Path $DataRoot $watchName) $bv
                Move-Item -LiteralPath $src -Destination $dest -Force
                $script:Cache.watch = $null
                Send-Response $stream 200 'application/json' '{"ok":true}'
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/watch') {
                $payload = [pscustomobject]@{ watches = @(Get-WatchStatesCached) }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/share') {
                $recent = @()
                if (Test-Path $ShareDir) {
                    foreach ($d in @(Get-ChildItem $ShareDir -Directory -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 6)) {
                        $recent += [pscustomobject]@{
                            name = $d.Name
                            path = $d.FullName
                            at   = $d.LastWriteTime.ToString('yyyy-MM-dd HH:mm')
                            png  = (Test-Path (Join-Path $d.FullName 'card.png'))
                            post = (Test-Path (Join-Path $d.FullName 'post.txt'))
                        }
                    }
                }
                Send-Response $stream 200 'application/json' ([pscustomobject]@{ recent = @($recent); shareDir = $ShareDir } | ConvertTo-Json -Depth 5)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/share') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $period = 'last30d'
                if ($req -and $req.PSObject.Properties['period'] -and $req.period) { $period = [string]$req.period }
                if ($period -notmatch '^(last\d{1,3}d|\d{4}-\d{2}|\d{4})$') {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid period"}'
                    $client.Close()
                    continue
                }
                $sections = ''
                if ($req -and $req.PSObject.Properties['sections']) {
                    $sections = ((@($req.sections) | ForEach-Object { [string]$_ }) -join ',')
                }
                if ($sections -notmatch '^[A-Za-z,]*$') {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"invalid sections"}'
                    $client.Close()
                    continue
                }
                $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (Get-BiliScriptPath -Name 'share.ps1' -Root $Root), '-Period', $period)
                if ($sections) { $argList += @('-Sections', $sections) }
                Start-Process -FilePath $ps -ArgumentList $argList -WindowStyle Hidden | Out-Null
                Send-Response $stream 200 'application/json' '{"ok":true,"started":true}'
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/backup-targets') {
                $targets = @()
                if ($Cfg.PSObject.Properties['BackupTargets'] -and $Cfg.BackupTargets) {
                    foreach ($t in @($Cfg.BackupTargets)) {
                        $targets += [pscustomobject]@{ path = [string]$t.Path; kind = [string]$t.Kind }
                    }
                }
                Send-Response $stream 200 'application/json' ([pscustomobject]@{ targets = @($targets) } | ConvertTo-Json -Depth 4)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/backup-targets') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $clean = @()
                foreach ($t in @($req.targets)) {
                    if (-not $t) { continue }
                    $p = ''
                    $k = 'primary'
                    if ($t.PSObject.Properties['path']) { $p = ([string]$t.path).Trim() }
                    if ($t.PSObject.Properties['kind']) { $k = ([string]$t.kind).Trim() }
                    if (-not $p) { continue }
                    if ($k -notin @('primary', 'mirror')) { $k = 'mirror' }
                    $clean += [pscustomobject]@{ Path = $p; Kind = $k }
                }
                if ($clean.Count -lt 1 -or $clean.Count -gt 3) {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"need 1-3 targets"}'
                    $client.Close()
                    continue
                }
                Set-Prop $Cfg 'BackupTargets' @($clean)
                Write-JsonFile $CfgFile $Cfg
                Send-Response $stream 200 'application/json' ([pscustomobject]@{ ok = $true; targets = @($clean) } | ConvertTo-Json -Depth 5)
            }
            elseif ($method -eq 'GET' -and $path -eq '/api/covers') {
                $payload = [pscustomobject]@{ covers = (Get-CoversStatusCached) }
                Send-Response $stream 200 'application/json' ($payload | ConvertTo-Json -Depth 6)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/covers/fetch') {
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                $folder = ''
                if ($req -and $req.PSObject.Properties['folder']) { $folder = [string]$req.folder }
                $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
                $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Get-BiliScriptPath -Name 'fetch-covers-hd.ps1' -Root $Root) + '"'
                if ($folder) { $argLine = $argLine + ' -Folder "' + $folder + '"' }
                Start-Process -FilePath $ps -ArgumentList $argLine -WindowStyle Hidden | Out-Null
                $script:Cache.covers = $null
                Send-Response $stream 200 'application/json' '{"ok":true}'
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/apply') {
                # Registering scheduled tasks is the one write that outlives the
                # settings page; require an explicit confirmation in the body.
                $req = $null
                try { $req = $body | ConvertFrom-Json } catch { }
                if (-not $req -or $req.confirm -ne $true) {
                    Send-Response $stream 400 'application/json' '{"ok":false,"error":"confirmation required"}'
                    $client.Close()
                    continue
                }
                $code = Invoke-ApplyTasks
                $script:Cache.tasks = $null
                $resp = [pscustomobject]@{
                    ok    = ($code -eq 0)
                    code  = $code
                    tasks = @(Get-TaskStates)
                }
                Send-Response $stream 200 'application/json' ($resp | ConvertTo-Json -Depth 8)
            }
            elseif ($method -eq 'POST' -and $path -eq '/api/quit') {
                Send-Response $stream 200 'application/json' '{"ok":true}'
                $client.Close()
                break
            }
            else {
                Send-Response $stream 404 'text/plain' 'not found'
            }
        } catch {
            try { [System.IO.File]::AppendAllText((Join-Path $env:TEMP 'bili-settings-server-error.log'), ((Get-Date).ToString('HH:mm:ss') + ' ' + $_.Exception.Message + ' @ ' + $_.ScriptStackTrace + "`r`n"), (New-Object System.Text.UTF8Encoding($false))) } catch { }
            try { Send-Response $stream 500 'text/plain' 'internal error' } catch { }
        } finally {
            try { $client.Close() } catch { }
        }
    }
} finally {
    try { $listener.Stop() } catch { }
    # Only the instance that owns the state file may remove it. An older
    # random-port instance exiting must not delete the state of the live
    # fixed-port instance.
    try {
        $curState = Get-Content -Raw -Encoding UTF8 $stateFile -ErrorAction Stop | ConvertFrom-Json
        if ([int]$curState.pid -eq $PID) { Remove-Item $stateFile -Force -ErrorAction SilentlyContinue }
    } catch { }
    Write-Host 'settings server stopped'
}
