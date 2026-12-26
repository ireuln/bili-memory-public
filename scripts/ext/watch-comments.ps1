#requires -version 5.1
<#
  watch-comments.ps1 - resident comment watcher for one Bilibili video.

  Samples the newest N pages of comments every IntervalSec seconds and writes:
    <DataRoot>\<Dirs.Watch>\<BV>\events.jsonl   new / suspect-gone / confirmed / reappeared
    <DataRoot>\<Dirs.Watch>\<BV>\state.json     counters + last sample, read by tray and web UI
    <DataRoot>\<Dirs.Watch>\<BV>\watch.pid      single-instance lock

  Stop it by creating stop.flag in the same folder (or killing the pid).
  Anonymous only: no cookies, no login state, read-only requests.

  Usage:
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\ext\watch-comments.ps1 -Bvid BV1ybxX6WEJK -IntervalSec 30
#>
[CmdletBinding()]
param(
    [string]$Bvid = '',
    [int]$IntervalSec = 5,
    [int]$WindowPages = 2,
    [int]$MaxMinutes = 0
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
$Cfg = [System.IO.File]::ReadAllText((Join-Path $Root 'config.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$DataRoot = [string]$Cfg.DataRoot

$bv = $Bvid.Trim()
if ($bv -match '/video/(BV[0-9A-Za-z]+)') { $bv = $Matches[1] }
if ($bv -notmatch '^BV[0-9A-Za-z]+$') { throw 'need -Bvid BVxxxxxxxx' }

$WatchName = '评论监控'
if ($Cfg.Dirs.PSObject.Properties['Watch'] -and $Cfg.Dirs.Watch) { $WatchName = [string]$Cfg.Dirs.Watch }
$OutDir = Join-Path (Join-Path $DataRoot $WatchName) $bv
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$PidFile = Join-Path $OutDir 'watch.pid'
$StateFile = Join-Path $OutDir 'state.json'
$EventsFile = Join-Path $OutDir 'events.jsonl'
$StopFlag = Join-Path $OutDir 'stop.flag'

if (Test-Path $PidFile) {
    $old = 0
    if ([int]::TryParse(([string](Get-Content $PidFile -Raw)).Trim(), [ref]$old)) {
        if (Get-Process -Id $old -ErrorAction SilentlyContinue) {
            Write-Host ('already running: pid ' + $old)
            exit 3
        }
    }
}
if (Test-Path $StopFlag) { Remove-Item $StopFlag -Force -ErrorAction SilentlyContinue }
[System.IO.File]::WriteAllText($PidFile, [string]$PID, (New-Object System.Text.UTF8Encoding($false)))
$utf8 = New-Object System.Text.UTF8Encoding($false)

$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
$h = @{ 'User-Agent' = $ua; 'Referer' = 'https://www.bilibili.com/' }
$T = @(46,47,18,2,53,8,23,32,15,50,10,31,58,3,45,35,27,43,5,49,33,9,42,19,29,28,14,39,12,38,41,13,37,48,7,16,24,55,40,61,26,17,0,1,60,51,30,4,22,25,54,21,56,59,6,63,57,62,11,36,20,34,44,52)
function Mix([string]$i, [string]$s) { $r = $i + $s; $sb = New-Object System.Text.StringBuilder; foreach ($x in $T) { [void]$sb.Append($r[$x]) }; $sb.ToString().Substring(0, 32) }
function Sign([hashtable]$P, [string]$mk) {
    $o = @{}; foreach ($k in $P.Keys) { $o[$k] = [string]$P[$k] }
    $o['wts'] = [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $parts = New-Object System.Collections.ArrayList
    foreach ($k in ($o.Keys | Sort-Object)) { $v = [regex]::Replace([string]$o[$k], "[!'()*]", ''); [void]$parts.Add($k + '=' + [Uri]::EscapeDataString($v)) }
    $q = $parts -join '&'
    $md5 = [Security.Cryptography.MD5]::Create()
    try { $b = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($q + $mk)) } finally { $md5.Dispose() }
    $q + '&w_rid=' + ([BitConverter]::ToString($b)).Replace('-', '').ToLowerInvariant()
}
function Get-Json([string]$Url) {
    # PS 5.1 has no -SkipHttpErrorCheck; catch WebException and keep the status.
    try {
        $r = Invoke-WebRequest -Uri $Url -Headers $h -TimeoutSec 25 -UseBasicParsing
        $o = $null; try { $o = $r.Content | ConvertFrom-Json } catch { }
        return [pscustomobject]@{ status = [int]$r.StatusCode; obj = $o }
    } catch {
        $sc = -1
        try { $sc = [int]$_.Exception.Response.StatusCode } catch { }
        return [pscustomobject]@{ status = $sc; obj = $null }
    }
}

# --- resolve video -----------------------------------------------------------
$view = Get-Json ('https://api.bilibili.com/x/web-interface/view?bvid=' + $bv)
if (-not $view.obj -or $view.obj.code -ne 0) { throw ('view failed for ' + $bv) }
$title = [string]$view.obj.data.title
$aid = [string]$view.obj.data.aid
Write-Host ('watching ' + $bv + ' aid=' + $aid + ' title=' + $title)

$nav = Get-Json 'https://api.bilibili.com/x/web-interface/nav'
$mk = Mix (([string]$nav.obj.data.wbi_img.img_url).Split('/')[-1].Split('.')[0]) (([string]$nav.obj.data.wbi_img.sub_url).Split('/')[-1].Split('.')[0])

$stats = @{ rounds = 0; requests = 0; risk = 0; errors = 0; newTotal = 0; goneTotal = 0; lastGoneAt = ''; lastSample = '' }
$prev = @{}
$pending = @{}
$recentGone = New-Object System.Collections.ArrayList
$evW = New-Object System.IO.StreamWriter($EventsFile, $true, $utf8)

function Write-State {
    $st = [ordered]@{
        bvid = $bv; title = $title; running = $true; pid = $PID
        started = $script:started; lastSample = $stats.lastSample
        intervalSec = $IntervalSec; windowPages = $WindowPages; rounds = $stats.rounds
        newTotal = $stats.newTotal; goneTotal = $stats.goneTotal; lastGoneAt = $stats.lastGoneAt
        risk = $stats.risk; errors = $stats.errors
        recentGone = @($recentGone)
    }
    $tmp = $StateFile + '.tmp'
    [System.IO.File]::WriteAllText($tmp, ($st | ConvertTo-Json -Depth 5), $utf8)
    Move-Item $tmp $StateFile -Force
}
$started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
Write-State

$endAt = if ($MaxMinutes -gt 0) { (Get-Date).AddMinutes($MaxMinutes) } else { (Get-Date).AddYears(10) }
try {
    while ((Get-Date) -lt $endAt) {
        if (Test-Path $StopFlag) { Write-Host 'stop flag found'; break }
        $roundStart = Get-Date
        $t0 = Get-Date
        $win = New-Object System.Collections.ArrayList
        $off = ''
        $ok = $true
        for ($p = 0; $p -lt $WindowPages; $p++) {
            $pstr = if ([string]::IsNullOrEmpty($off)) { '{"offset":""}' } else { '{"offset":"' + ($off -replace '"', '') + '"}' }
            $q = Sign @{ oid = $aid; type = '1'; mode = '2'; pagination_str = $pstr; plat = '1'; web_location = '1315875' } $mk
            $stats.requests++
            $resp = $null
            for ($try = 0; $try -lt 3 -and -not $resp; $try++) {
                try { $resp = Get-Json ('https://api.bilibili.com/x/v2/reply/wbi/main?' + $q) } catch { Start-Sleep -Milliseconds 800 }
            }
            if (-not $resp -or -not $resp.obj -or $resp.obj.code -ne 0) { $ok = $false; break }
            foreach ($r in @($resp.obj.data.replies)) {
                [void]$win.Add([pscustomobject]@{ rpid = [string]$r.rpid; uname = [string]$r.member.uname; ctime = [int64]$r.ctime; msg = [string]$r.content.message })
            }
            if ($resp.obj.data.cursor.is_end -eq $true) { break }
            $off = [string]$resp.obj.data.cursor.pagination_reply.next_offset
            if ([string]::IsNullOrEmpty($off)) { break }
            Start-Sleep -Milliseconds (600 + (Get-Random -Minimum 0 -Maximum 400))
        }
        if (-not $ok) {
            $stats.errors++
            $stats.risk++
            Write-Host ('sample failed at ' + (Get-Date).ToString('HH:mm:ss') + '; backoff 60s')
            Start-Sleep -Seconds 60
            if ($stats.risk -ge 3) { Write-Host 'risk circuit breaker'; break }
            continue
        }
        $cur = @{}
        foreach ($r in $win) { $cur[$r.rpid] = $r }
        $minCtime = ($win | Measure-Object -Property ctime -Minimum).Minimum
        $newCount = 0; $suspect = 0
        # Resolve last round's pending disappears BEFORE tracking new ones.
        # Otherwise a comment missed for the first time this round would be
        # written as suspect-gone and immediately confirmed in the same tick,
        # which is why every vanished comment used to show up twice.
        foreach ($id in @($pending.Keys)) {
            if ($cur.ContainsKey($id)) {
                $evW.WriteLine(([ordered]@{ ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); kind = 'reappeared'; rpid = $id; uname = $pending[$id].uname; msg = $pending[$id].msg } | ConvertTo-Json -Compress))
                $pending.Remove($id)
            } else {
                $evW.WriteLine(([ordered]@{ ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); kind = 'confirmed'; rpid = $id; uname = $pending[$id].uname; ctime = $pending[$id].ctime; msg = $pending[$id].msg } | ConvertTo-Json -Compress))
                $pending.Remove($id)
            }
        }
        foreach ($id in $cur.Keys) {
            if (-not $prev.ContainsKey($id)) {
                $newCount++; $stats.newTotal++
                $evW.WriteLine(([ordered]@{ ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); kind = 'new'; rpid = $id; uname = $cur[$id].uname; ctime = $cur[$id].ctime; msg = $cur[$id].msg } | ConvertTo-Json -Compress))
            }
        }
        foreach ($id in $prev.Keys) {
            if (-not $cur.ContainsKey($id)) {
                $row = $prev[$id]
                if ($row.ctime -ge $minCtime) {
                    $suspect++; $stats.goneTotal++; $stats.lastGoneAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                    $ev = [ordered]@{ ts = $stats.lastGoneAt; kind = 'suspect-gone'; rpid = $id; uname = $row.uname; ctime = $row.ctime; msg = $row.msg }
                    $evW.WriteLine(($ev | ConvertTo-Json -Compress))
                    $pending[$id] = $ev
                    [void]$recentGone.Insert(0, $ev)
                    while ($recentGone.Count -gt 20) { $recentGone.RemoveAt($recentGone.Count - 1) }
                }
            }
        }
        $evW.Flush()
        $stats.rounds++
        $stats.lastSample = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $prev = $cur
        Write-State
        $wait = [int]($IntervalSec * 1000) - [int]((Get-Date) - $t0).TotalMilliseconds
        if ($wait -gt 0) {
            # jitter +-15% so the cadence is not a fixed-period fingerprint
            $jitter = [int]((Get-Random -Minimum 0 -Maximum ([int]($IntervalSec * 300))))
            Start-Sleep -Milliseconds ([math]::Max(200, $wait + $jitter - [int]($IntervalSec * 150)))
        }
    }
} finally {
    $evW.Close()
    $st = [ordered]@{ bvid = $bv; title = $title; running = $false; pid = $PID; started = $started; lastSample = $stats.lastSample; intervalSec = $IntervalSec; windowPages = $WindowPages; rounds = $stats.rounds; newTotal = $stats.newTotal; goneTotal = $stats.goneTotal; lastGoneAt = $stats.lastGoneAt; risk = $stats.risk; errors = $stats.errors; recentGone = @($recentGone) }
    $tmp = $StateFile + '.tmp'
    [System.IO.File]::WriteAllText($tmp, ($st | ConvertTo-Json -Depth 5), $utf8)
    Move-Item $tmp $StateFile -Force
    Remove-Item $PidFile -Force -ErrorAction SilentlyContinue
    Write-Host ('watcher stopped: rounds=' + $stats.rounds + ' new=' + $stats.newTotal + ' gone=' + $stats.goneTotal)
}
