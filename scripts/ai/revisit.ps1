#requires -version 5.1
<#
  revisit.ps1 - T5 "delayed revisit" local queue + anonymous comment snapshots.

  Read-only towards Bilibili (anonymous GET, no cookies, no posting).
    -Mark <BV|url> [-DelayDays 7 | -DelaySeconds N] [-Note text]
        Take a baseline comment snapshot now and queue a return visit.
    -List
        Show the queue.
    -RunDue [-Now <iso>]
        For every pending entry whose dueAt <= now: take a new snapshot,
        diff it against the baseline (new comments, top-5 hot new comments,
        keyword movers, view/danmaku/fav delta) and mark it done.

  Data (default under <DataRoot>\延时回看, override with -RevisitDir):
    queue.json                              the queue (atomic replace)
    <bvid>\<snapshotId>.json                immutable comment snapshots
  Anonymous comment API only exposes a limited window; every diff says so.
  Exit codes: 0 ok, 2 bad arguments, 4 some network/snapshot step failed.
#>
[CmdletBinding()]
param(
    [string]$Mark = '',
    [int]$DelayDays = 7,
    [int]$DelaySeconds = 0,
    [string]$Note = '',
    [switch]$List,
    [switch]$RunDue,
    [int]$Pages = 2,
    [int]$PageDelayMs = 800,
    [int]$TermsTop = 8,
    [string]$Now = '',
    [string]$DataRoot = '',
    [string]$ConfigFile = '',
    [string]$RevisitDir = '',
    [switch]$Json
)
$ErrorActionPreference = 'Continue'
try { $encOut = New-Object System.Text.UTF8Encoding($false); [Console]::OutputEncoding = $encOut; $OutputEncoding = $encOut } catch { }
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
. (Join-Path $Root 'lib\revisit.ps1')
$utf8 = New-Object System.Text.UTF8Encoding($false)

# ---- config / paths / clock -------------------------------------------------
$cfgPath = if ($ConfigFile) { if ([System.IO.Path]::IsPathRooted($ConfigFile)) { $ConfigFile } else { Join-Path (Get-Location).Path $ConfigFile } } else { Join-Path $Root 'config.json' }
$Cfg = $null
try { $Cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { Write-Host ('revisit: cannot read config: ' + $_.Exception.Message); exit 2 }
if (-not $DataRoot) { $DataRoot = [string]$Cfg.DataRoot }
if (-not $DataRoot) { Write-Host 'revisit: DataRoot missing'; exit 2 }
$dirName = if ($RevisitDir) { $RevisitDir } else { Get-RevisitDirName $Cfg }
$Base = Join-Path $DataRoot $dirName
$QueuePath = Join-Path $Base 'queue.json'
$nowDto = [DateTimeOffset]::Now
if ($Now) {
    $parsedNow = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse($Now, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$parsedNow)) { Write-Host ('revisit: invalid -Now: ' + $Now); exit 2 }
    $nowDto = $parsedNow
}
function Format-RevisitIso([DateTimeOffset]$d) { return $d.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture) }
function Parse-RevisitIso([string]$s) {
    $d = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$d)) { return $d }
    return $null
}

# ---- anonymous Bilibili read helpers (same WBI scheme as watch-comments.ps1) -
$ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36'
$hdr = @{ 'User-Agent' = $ua; 'Referer' = 'https://www.bilibili.com/' }
$T = @(46,47,18,2,53,8,23,32,15,50,10,31,58,3,45,35,27,43,5,49,33,9,42,19,29,28,14,39,12,38,41,13,37,48,7,16,24,55,40,61,26,17,0,1,60,51,30,4,22,25,54,21,56,59,6,63,57,62,11,36,20,34,44,52)
function Invoke-Mix([string]$i, [string]$s) { $r = $i + $s; $sb = New-Object System.Text.StringBuilder; foreach ($x in $T) { [void]$sb.Append($r[$x]) }; return $sb.ToString().Substring(0, 32) }
function Invoke-Sign([hashtable]$P, [string]$mk) {
    $o = @{}; foreach ($k in $P.Keys) { $o[$k] = [string]$P[$k] }
    $o['wts'] = [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $parts = New-Object System.Collections.ArrayList
    foreach ($k in ($o.Keys | Sort-Object)) { $v = [regex]::Replace([string]$o[$k], "[!'()*]", ''); [void]$parts.Add($k + '=' + [Uri]::EscapeDataString($v)) }
    $q = $parts -join '&'
    $md5 = [Security.Cryptography.MD5]::Create()
    try { $b = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($q + $mk)) } finally { $md5.Dispose() }
    return $q + '&w_rid=' + ([BitConverter]::ToString($b)).Replace('-', '').ToLowerInvariant()
}
function Get-RevisitJson([string]$Url) {
    try {
        $r = Invoke-WebRequest -Uri $Url -Headers $hdr -TimeoutSec 25 -UseBasicParsing
        $o = $null; try { $o = $r.Content | ConvertFrom-Json } catch { }
        return [pscustomobject]@{ status = [int]$r.StatusCode; obj = $o }
    } catch {
        $sc = -1; try { $sc = [int]$_.Exception.Response.StatusCode } catch { }
        return [pscustomobject]@{ status = $sc; obj = $null }
    }
}

function Get-RevisitSnapshot {
    param([string]$Bv, [int]$WindowPages)
    $view = Get-RevisitJson ('https://api.bilibili.com/x/web-interface/view?bvid=' + $Bv)
    if (-not $view.obj -or $view.obj.code -ne 0 -or -not $view.obj.data) { throw ('view failed for ' + $Bv + ' (http ' + $view.status + ')') }
    $vdata = $view.obj.data
    $title = [string]$vdata.title; $aid = [string]$vdata.aid
    $stat = $vdata.stat
    $nav = Get-RevisitJson 'https://api.bilibili.com/x/web-interface/nav'
    # anonymous nav answers code -101 but still carries data.wbi_img; only the keys are needed here
if (-not $nav.obj -or -not $nav.obj.data -or -not $nav.obj.data.wbi_img -or -not $nav.obj.data.wbi_img.img_url -or -not $nav.obj.data.wbi_img.sub_url) { throw 'nav/wbi_img failed' }
    $mk = Invoke-Mix (([string]$nav.obj.data.wbi_img.img_url).Split('/')[-1].Split('.')[0]) (([string]$nav.obj.data.wbi_img.sub_url).Split('/')[-1].Split('.')[0])
    $all = New-Object System.Collections.ArrayList
    $off = ''; $pagesFetched = 0; $endReached = $false
    for ($p = 0; $p -lt [Math]::Max(1, $WindowPages); $p++) {
        $pstr = if ([string]::IsNullOrEmpty($off)) { '{"offset":""}' } else { '{"offset":"' + ($off -replace '"', '') + '"}' }
        $q = Invoke-Sign @{ oid = $aid; type = '1'; mode = '2'; pagination_str = $pstr; plat = '1'; web_location = '1315875' } $mk
        $resp = Get-RevisitJson ('https://api.bilibili.com/x/v2/reply/wbi/main?' + $q)
        if (-not $resp.obj -or $resp.obj.code -ne 0) {
            $c = -1; if ($resp.obj) { $c = $resp.obj.code }
            throw ('reply API failed at page ' + ($p + 1) + ' (code ' + $c + ', http ' + $resp.status + ')')
        }
        $pagesFetched++
        foreach ($r in @($resp.obj.data.replies)) {
            if (-not $r) { continue }
            $lk = 0L; try { $lk = [long]$r.like } catch { }
            $rc = 0; try { $rc = [int]$r.rcount } catch { }
            $ct = 0L; try { $ct = [long]$r.ctime } catch { }
            $msg = ''; try { $msg = [string]$r.content.message } catch { }
            $un = ''; try { $un = [string]$r.member.uname } catch { }
            [void]$all.Add([ordered]@{ rpid = [string]$r.rpid; uname = $un; ctime = $ct; msg = $msg; like = $lk; rcount = $rc })
        }
        if ($resp.obj.data.cursor.is_end -eq $true) { $endReached = $true; break }
        $off = [string]$resp.obj.data.cursor.pagination_reply.next_offset
        if ([string]::IsNullOrEmpty($off)) { $endReached = $true; break }
        if ($p -lt ([Math]::Max(1, $WindowPages) - 1) -and $PageDelayMs -gt 0) { Start-Sleep -Milliseconds $PageDelayMs }
    }
    $comments = @($all.ToArray())
    $msgs = @($comments | ForEach-Object { [string]$_.msg })
    $kw = @(Get-RevisitTopTerms -Messages $msgs -Top $TermsTop)
    $sid = $nowDto.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
    return [ordered]@{
        schema = 'bili-revisit-snapshot/0.1'; snapshotId = $sid; bvid = $Bv; aid = $aid; title = $title
        takenAt = (Format-RevisitIso $nowDto); windowPages = $WindowPages; pagesFetched = $pagesFetched; endReached = [bool]$endReached
        commentCount = $comments.Count; comments = $comments; keywords = @($kw | ForEach-Object { [ordered]@{ term = [string]$_.term; count = [int]$_.count } })
        stats = [ordered]@{ view = $(if ($stat) { [long]$stat.view } else { $null }); danmaku = $(if ($stat) { [long]$stat.danmaku } else { $null }); fav = $(if ($stat) { [long]$stat.favorite } else { $null }); source = 'view' }
        anonymous = $true
        note = 'Only comments visible anonymously in the sampled window are captured; this is not the full comment section.'
    }
}

function Save-RevisitSnapshotFile {
    param([string]$Bv, $Snap)
    $dir = Join-Path $Base $Bv
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $rel = Join-Path $Bv ($Snap.snapshotId + '.json')
    $dest = Join-Path $Base $rel
    $tmp = Join-Path $dir ('.snap-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($tmp, ($Snap | ConvertTo-Json -Depth 10), $utf8)
        [System.IO.File]::Move($tmp, $dest)
    } catch {
        try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } } catch { }
        throw
    }
    return $rel
}

if ($DelayDays -lt 0 -or $DelaySeconds -lt 0 -or $Pages -lt 1 -or $Pages -gt 20) { Write-Host 'revisit: invalid numeric parameter'; exit 2 }
$modes = 0; foreach ($m in @([bool]$Mark, [bool]$List, [bool]$RunDue)) { if ($m) { $modes++ } }
if ($modes -ne 1) { Write-Host 'revisit: choose exactly one of -Mark <BV> | -List | -RunDue'; exit 2 }

# ---- -Mark ------------------------------------------------------------------
if ($Mark) {
    $bv = $Mark.Trim(); if ($bv -match '/video/(BV[0-9A-Za-z]+)') { $bv = $Matches[1] }
    if ($bv -notmatch '^BV[0-9A-Za-z]+$') { Write-Host 'revisit: -Mark needs a BV id or video URL'; exit 2 }
    $delaySec = if ($DelaySeconds -gt 0) { [long]$DelaySeconds } else { [long]$DelayDays * 86400 }
    if ($delaySec -le 0) { Write-Host 'revisit: delay must be > 0 seconds'; exit 2 }
    $markedIso = Format-RevisitIso $nowDto
    $dueDto = $nowDto.AddSeconds($delaySec)
    $baselineOk = $true; $baseErr = ''; $snap = $null; $rel = $null
    try {
        $cand = Get-RevisitSnapshot -Bv $bv -WindowPages $Pages
        $savedRel = Save-RevisitSnapshotFile -Bv $bv -Snap $cand
        if (-not $savedRel) { throw 'snapshot save returned no path' }
        $snap = $cand; $rel = [string]$savedRel
    } catch {
        # a fetched-but-unsaved snapshot is NOT a baseline: drop it so no
        # snapshotId/commentCount is recorded as if the evidence existed
        $baselineOk = $false; $baseErr = $_.Exception.Message; $snap = $null; $rel = $null
    }
    $queue = $null
    try { $queue = Get-RevisitQueue -Path $QueuePath } catch { Write-Host ('revisit: queue unreadable: ' + $_.Exception.Message); exit 2 }
    $entries = @($queue.entries)
    $id = $bv + '-' + $nowDto.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 4)
    $entry = [ordered]@{
        id = $id; bvid = $bv; aid = $(if ($snap) { [string]$snap.aid } else { '' }); title = $(if ($snap) { [string]$snap.title } else { '' })
        note = $Note; markedAt = $markedIso; dueAt = (Format-RevisitIso $dueDto); delaySeconds = $delaySec; delayDays = [Math]::Round($delaySec / 86400.0, 2)
        status = 'pending'; attempts = 0; lastAttemptAt = $null; lastError = $null
        baseline = [ordered]@{ ok = [bool]$baselineOk; at = $markedIso; snapshotId = $(if ($snap) { [string]$snap.snapshotId } else { $null }); file = $rel; commentCount = $(if ($snap) { [int]$snap.commentCount } else { $null }); endReached = $(if ($snap) { [bool]$snap.endReached } else { $null }); error = $(if ($baselineOk) { $null } else { $baseErr }) }
        latest = $null
    }
    $entries += $entry
    $newQueue = [ordered]@{ schema = 'bili-revisit-queue/0.1'; updatedAt = $markedIso; entries = @($entries) }
    try { Save-RevisitQueue -Path $QueuePath -Queue $newQueue } catch { Write-Host ('revisit: cannot save queue: ' + $_.Exception.Message); exit 2 }
    if ($Json) { Write-Output ($entry | ConvertTo-Json -Depth 8) } else {
        Write-Host ('queued ' + $id + ' bvid=' + $bv + ' due=' + $entry.dueAt + ' baseline=' + $(if ($baselineOk) { 'ok(' + $snap.commentCount + ' comments)' } else { 'FAILED: ' + $baseErr }))
    }
    if (-not $baselineOk) { exit 4 }
    exit 0
}

# ---- -List ------------------------------------------------------------------
if ($List) {
    $queue = $null
    try { $queue = Get-RevisitQueue -Path $QueuePath } catch { Write-Host ('revisit: queue unreadable: ' + $_.Exception.Message); exit 2 }
    $rows = @()
    foreach ($e in @($queue.entries)) {
        $due = Parse-RevisitIso ([string]$e.dueAt)
        $days = $null; if ($due) { $days = [Math]::Ceiling(($due - $nowDto).TotalDays) }
        $rows += [ordered]@{ id = [string]$e.id; bvid = [string]$e.bvid; title = [string]$e.title; status = [string]$e.status; markedAt = [string]$e.markedAt; dueAt = [string]$e.dueAt; daysUntilDue = $days; baselineOk = [bool]$e.baseline.ok; latestSnapshotId = $(if ($e.latest) { [string]$e.latest.snapshotId } else { $null }); latestNewCount = $(if ($e.latest -and $e.latest.diff) { [int]$e.latest.diff.newCount } else { $null }); lastError = $e.lastError }
    }
    if ($Json) { Write-Output (@{ schema = 'bili-revisit-queue/0.1'; now = (Format-RevisitIso $nowDto); count = $rows.Count; items = $rows } | ConvertTo-Json -Depth 8) }
    else { foreach ($r in $rows) { Write-Host ($r.id + ' ' + $r.bvid + ' status=' + $r.status + ' due=' + $r.dueAt + ' baselineOk=' + $r.baselineOk) } }
    exit 0
}

# ---- -RunDue ----------------------------------------------------------------
$queue = $null
try { $queue = Get-RevisitQueue -Path $QueuePath } catch { Write-Host ('revisit: queue unreadable: ' + $_.Exception.Message); exit 2 }
$entries = @($queue.entries)
# work on plain hashtable copies so mutation is explicit before re-serialising
$qList = New-Object System.Collections.ArrayList
foreach ($e in $entries) { [void]$qList.Add($e) }
$dueIdx = @(Get-RevisitDueOrder -Entries $qList -NowDto $nowDto)
$doneCount = 0; $failedCount = 0; $results = @()
$fetchHook = { param($bvid, $pg) Get-RevisitSnapshot -Bv $bvid -WindowPages $pg }
$saveHook = { param($bvid, $snapObj) Save-RevisitSnapshotFile -Bv $bvid -Snap $snapObj }
$readHook = {
    param($relPath)
    $bfile = Join-Path $Base ([string]$relPath)
    if (-not (Test-Path -LiteralPath $bfile)) { throw ('baseline snapshot file missing: ' + [string]$relPath) }
    return ([System.IO.File]::ReadAllText($bfile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
}
foreach ($i in $dueIdx) {
    $e = $qList[$i]
    $r = Invoke-RevisitDueEntry -Entry $e -NowDto $nowDto -Pages $Pages -Fetch $fetchHook -Save $saveHook -ReadBaseline $readHook
    if ($r.ok) { $doneCount++ } else { $failedCount++ }
    $results += $r.item
    $newQueue = [ordered]@{ schema = 'bili-revisit-queue/0.1'; updatedAt = (Format-RevisitIso $nowDto); entries = @($qList.ToArray()) }
    try { Save-RevisitQueue -Path $QueuePath -Queue $newQueue } catch { Write-Host ('revisit: cannot save queue after ' + $e.id + ': ' + $_.Exception.Message); exit 2 }
    if ($PageDelayMs -gt 0 -and $results.Count -lt $dueIdx.Count) { Start-Sleep -Milliseconds $PageDelayMs }
}
$summary = [ordered]@{ schema = 'bili-revisit-run/0.1'; now = (Format-RevisitIso $nowDto); due = $dueIdx.Count; done = $doneCount; failed = $failedCount; items = $results }
if ($Json) { Write-Output ($summary | ConvertTo-Json -Depth 10) } else { Write-Host ('revisit run: due=' + $dueIdx.Count + ' done=' + $doneCount + ' failed=' + $failedCount); foreach ($r in $results) { Write-Host ('  ' + $r.bvid + ' ok=' + $r.ok + $(if ($r.ok) { ' new=' + [string]$r.newCount } else { ' error=' + $r.error })) } }
if ($failedCount -gt 0) { exit 4 }
exit 0
