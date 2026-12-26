#requires -version 5.1
# Pure helpers for T5 delayed revisit (queue + comment snapshot diff).
# ASCII only (Windows PowerShell 5.1 safe); Chinese directory name is built
# from code points. Dot-sourced by revisit.ps1, preset.ps1 and tests.

function Format-RevisitIso([DateTimeOffset]$d) { return $d.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture) }
function Parse-RevisitIso([string]$s) {
    $d = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($s, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal, [ref]$d)) { return $d }
    return $null
}

function Get-RevisitDirName {
    param($Cfg, [string]$Fallback = '')
    if ($Cfg -and $Cfg.Dirs -and $Cfg.Dirs.PSObject.Properties['Revisit'] -and $Cfg.Dirs.Revisit) { return [string]$Cfg.Dirs.Revisit }
    if ($Fallback) { return $Fallback }
    return (([string]([char]0x5ef6)) + ([string]([char]0x65f6)) + ([string]([char]0x56de)) + ([string]([char]0x770b)))
}

function Get-RevisitQueue {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [pscustomobject]@{ schema = 'bili-revisit-queue/0.1'; entries = @() } }
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    $q = $raw | ConvertFrom-Json
    if (-not $q -or -not $q.PSObject.Properties['schema'] -or [string]$q.schema -ne 'bili-revisit-queue/0.1') { throw 'revisit queue: unsupported or missing schema' }
    if (-not $q.PSObject.Properties['entries'] -or $null -eq $q.entries) { throw 'revisit queue: missing entries array' }
    if (-not ($q.entries -is [System.Array])) { throw 'revisit queue: entries must be an array' }
    return $q
}

function Save-RevisitQueue {
    param([string]$Path, $Queue)
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    $enc = New-Object System.Text.UTF8Encoding($false)
    $tmp = Join-Path $dir ('.revisit-queue-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($tmp, ($Queue | ConvertTo-Json -Depth 12), $enc)
        if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [System.IO.File]::Move($tmp, $Path) }
    } catch {
        try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } } catch { }
        throw
    }
}

function Get-RevisitTopTerms {
    param([string[]]$Messages, [int]$Top = 8)
    if ($Top -le 0) { return @() }
    # Very small stop list (single CJK characters too common to be informative).
    $stopHex = @(0x7684,0x4e86,0x662f,0x6211,0x4f60,0x4ed6,0x5979,0x5b83,0x5c31,0x90fd,0x4e5f,0x5f88,0x554a,0x5427,0x5462,0x5417,0x8fd9,0x90a3,0x6709,0x4e0d,0x5728,0x548c,0x4e0e,0x4e2a,0x4eec,0x4e00,0x4e0a,0x4e0b,0x4e2d,0x4eba,0x8bf4,0x8981,0x4f1a,0x5230,0x5bf9,0x5440,0x54c8,0x561b,0x54e6,0x4e48,0x8fd8,0x628a,0x88ab,0x7ed9,0x8ba9,0x7740,0x8fc7,0x53c8,0x4f46,0x800c,0x53ca,0x6216,0x7b49,0x91cc,0x540e,0x524d)
    $stop = @{}
    foreach ($h in $stopHex) { $stop[[char]$h] = 1 }
    $counts = @{}
    foreach ($m in @($Messages)) {
        if (-not $m) { continue }
        # URLs would otherwise leak into ASCII terms (https, example, com, video123);
        # strip the whole http(s) token before any extraction.
        $s = [regex]::Replace([string]$m, '(?i)https?://[a-z0-9\-._~:/?#@!$&()*+,;=%\[\]]+', ' ')
        $s = [regex]::Replace($s, '\[[^\]]{1,16}\]', ' ')
        foreach ($w in [regex]::Matches($s, '[A-Za-z][A-Za-z0-9_]{1,}')) {
            $t = $w.Value.ToLowerInvariant()
            if ($t.Length -gt 24) { continue }
            if ($counts.ContainsKey($t)) { $counts[$t]++ } else { $counts[$t] = 1 }
        }
        foreach ($run in [regex]::Matches($s, '[\u4e00-\u9fff]+')) {
            $r = $run.Value
            for ($i = 0; $i -le $r.Length - 2; $i++) {
                $a = $r[$i]; $b = $r[$i + 1]
                if ($stop.ContainsKey($a) -or $stop.ContainsKey($b)) { continue }
                $t = [string]$a + [string]$b
                if ($counts.ContainsKey($t)) { $counts[$t]++ } else { $counts[$t] = 1 }
            }
        }
    }
    $items = @()
    foreach ($k in $counts.Keys) {
        if ($counts[$k] -lt 2) { continue }
        $items += [pscustomobject]@{ term = [string]$k; count = [int]$counts[$k] }
    }
    $sorted = @($items | Sort-Object -Property @{ Expression = { $_.count }; Descending = $true }, @{ Expression = { $_.term }; Descending = $false })
    return @($sorted | Select-Object -First $Top)
}

function Compare-RevisitSnapshot {
    param($Baseline, $Current, [int]$TopNewCount = 5)
    # Normalise both sides through JSON: a snapshot in memory is an ordered
    # dictionary (nested stats is not a PSCustomObject), while one read back
    # from disk is PSCustomObject. Property lookups below then behave the same.
    $Baseline = ($Baseline | ConvertTo-Json -Depth 10 | ConvertFrom-Json)
    $Current = ($Current | ConvertTo-Json -Depth 10 | ConvertFrom-Json)
    $baseMap = @{}; foreach ($c in @($Baseline.comments)) { $baseMap[[string]$c.rpid] = $c }
    $curMap = @{}; foreach ($c in @($Current.comments)) { $curMap[[string]$c.rpid] = $c }
    $new = @()
    foreach ($c in @($Current.comments)) { if (-not $baseMap.ContainsKey([string]$c.rpid)) { $new += $c } }
    $missingFromWindow = 0
    foreach ($k in $baseMap.Keys) { if (-not $curMap.ContainsKey([string]$k)) { $missingFromWindow++ } }
    $hotNew = @($new | Sort-Object -Property @{ Expression = { [long]$_.like }; Descending = $true }, @{ Expression = { [long]$_.ctime }; Descending = $true }, @{ Expression = { [string]$_.rpid }; Descending = $false } | Select-Object -First ([Math]::Max(0, $TopNewCount)) | ForEach-Object { [ordered]@{ rpid = [string]$_.rpid; uname = [string]$_.uname; ctime = [long]$_.ctime; like = [long]$_.like; msg = [string]$_.msg } })
    $statsDelta = @()
    foreach ($f in 'view', 'danmaku', 'fav') {
        $bv = $null; $cv = $null
        $bp = $Baseline.stats.PSObject.Properties[$f]; if ($bp) { $bv = $bp.Value }
        $cp = $Current.stats.PSObject.Properties[$f]; if ($cp) { $cv = $cp.Value }
        $dv = $null
        if ($null -ne $bv -and $null -ne $cv) { $dv = [long]$cv - [long]$bv }
        $statsDelta += [ordered]@{ field = $f; before = $bv; after = $cv; delta = $dv }
    }
    $bk = @{}; foreach ($k in @($Baseline.keywords)) { if ($k) { $bk[[string]$k.term] = [int]$k.count } }
    $ck = @{}; foreach ($k in @($Current.keywords)) { if ($k) { $ck[[string]$k.term] = [int]$k.count } }
    $added = @(); $removed = @(); $movers = @()
    foreach ($t in $ck.Keys) {
        if (-not $bk.ContainsKey($t)) { $added += [pscustomobject]@{ term = [string]$t; count = [int]$ck[$t] } }
    }
    foreach ($t in $bk.Keys) {
        if (-not $ck.ContainsKey($t)) { $removed += [pscustomobject]@{ term = [string]$t; count = [int]$bk[$t] } }
    }
    foreach ($t in $ck.Keys) {
        if ($bk.ContainsKey($t)) {
            $d = [int]$ck[$t] - [int]$bk[$t]
            if ([Math]::Abs($d) -ge 2) { $movers += [pscustomobject]@{ term = [string]$t; before = [int]$bk[$t]; after = [int]$ck[$t]; delta = [int]$d } }
        }
    }
    $added = @($added | Sort-Object -Property @{ Expression = { $_.count }; Descending = $true }, @{ Expression = { $_.term }; Descending = $false } | Select-Object -First 8)
    $removed = @($removed | Sort-Object -Property @{ Expression = { $_.count }; Descending = $true }, @{ Expression = { $_.term }; Descending = $false } | Select-Object -First 8)
    $movers = @($movers | Sort-Object -Property @{ Expression = { [Math]::Abs($_.delta) }; Descending = $true }, @{ Expression = { $_.term }; Descending = $false } | Select-Object -First 8)
    $partial = (-not [bool]$Baseline.endReached) -or (-not [bool]$Current.endReached)
    return [ordered]@{
        baselineAt = [string]$Baseline.takenAt; currentAt = [string]$Current.takenAt
        baselineCount = @($Baseline.comments).Count; currentCount = @($Current.comments).Count
        newCount = @($new).Count; missingFromWindowCount = $missingFromWindow
        topNewComments = @($hotNew)
        keywords = [ordered]@{ added = @($added | ForEach-Object { [ordered]@{ term = $_.term; count = $_.count } }); removed = @($removed | ForEach-Object { [ordered]@{ term = $_.term; count = $_.count } }); movers = @($movers | ForEach-Object { [ordered]@{ term = $_.term; before = $_.before; after = $_.after; delta = $_.delta } }) }
        statsDelta = @($statsDelta)
        partialWindow = [bool]$partial
        note = 'Counts cover only comments captured in the sampled window during monitoring, not the full site. missingFromWindowCount means "not present in the sampled window", not confirmed deletion.'
    }
}

function Get-RevisitDueOrder {
    # Indices of pending entries whose dueAt <= now, ordered by the parsed
    # instant (not by the raw string, so mixed offsets compare correctly) and
    # then by entry id ascending as the deterministic tie-break.
    param($Entries, [DateTimeOffset]$NowDto)
    $arr = @($Entries)
    $keyed = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $arr.Count; $i++) {
        $e = $arr[$i]
        if (-not $e -or [string]$e.status -ne 'pending') { continue }
        $due = Parse-RevisitIso ([string]$e.dueAt)
        if ($due -and $due -le $NowDto) {
            [void]$keyed.Add([pscustomobject]@{ idx = [int]$i; ticks = [long]$due.UtcDateTime.Ticks; id = [string]$e.id })
        }
    }
    $sorted = @($keyed | Sort-Object -Property @{ Expression = { $_.ticks }; Descending = $false }, @{ Expression = { $_.id }; Descending = $false })
    $out = @(); foreach ($k in $sorted) { $out += [int]$k.idx }
    return $out
}

function Invoke-RevisitDueEntry {
    # Processes one due entry with injectable IO so failure paths are testable
    # offline. -Fetch(bv,pages) returns a snapshot object; -Save(bv,snap) must
    # persist it and return its relative path (or throw); -ReadBaseline(rel)
    # returns the stored baseline snapshot (or throws).
    # Outcomes:
    #   done            result.ok=true,  entry.status='done', latest.ok=true
    #   retry-pending   result.ok=false, entry stays pending with lastError
    #                   (network failure OR snapshot could not be saved)
    #   failed          result.ok=false, entry.status='failed' (baseline unusable
    #                   or the diff could not be computed)
    param($Entry, [DateTimeOffset]$NowDto, [int]$Pages = 2, [scriptblock]$Fetch, [scriptblock]$Save, [scriptblock]$ReadBaseline, [int]$TopNewCount = 5)
    $e = $Entry
    $bv = [string]$e.bvid
    $at = $NowDto.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture)
    $att = 0; try { $att = [int]$e.attempts } catch { $att = 0 }
    $e | Add-Member -NotePropertyName attempts -NotePropertyValue ($att + 1) -Force
    $e | Add-Member -NotePropertyName lastAttemptAt -NotePropertyValue $at -Force

    $baselineOk = ($null -ne $e.baseline -and [bool]$e.baseline.ok -and [bool]$e.baseline.file)
    if (-not $baselineOk) {
        $msg0 = 'baseline snapshot unavailable (captured at mark time); nothing to compare'
        $e | Add-Member -NotePropertyName status -NotePropertyValue 'failed' -Force
        $e | Add-Member -NotePropertyName lastError -NotePropertyValue $msg0 -Force
        return [ordered]@{ ok = $false; status = 'failed'; item = [ordered]@{ id = [string]$e.id; bvid = $bv; ok = $false; error = $msg0; dueAt = [string]$e.dueAt; baselineOk = $false } }
    }

    $snap = $null; $rel = $null; $err = ''
    try {
        $cand = & $Fetch $bv $Pages
        if (-not $cand) { throw 'snapshot fetch returned nothing' }
        $saved = & $Save $bv $cand
        if (-not $saved) { throw 'snapshot save returned no path' }
        $snap = $cand; $rel = [string]$saved
    } catch { $err = $_.Exception.Message; $snap = $null; $rel = $null }
    if (-not $snap -or -not $rel) {
        # no evidence file on disk => not done and no latest.ok=true; retry later
        $msg = 'snapshot capture or save failed: ' + $err
        $e | Add-Member -NotePropertyName lastError -NotePropertyValue $msg -Force
        return [ordered]@{ ok = $false; status = 'pending'; item = [ordered]@{ id = [string]$e.id; bvid = $bv; ok = $false; error = $msg; dueAt = [string]$e.dueAt; baselineOk = $true } }
    }

    $diff = $null; $diffError = $null
    try {
        $bsnap = & $ReadBaseline ([string]$e.baseline.file)
        if (-not $bsnap) { throw 'baseline reader returned nothing' }
        $diff = Compare-RevisitSnapshot -Baseline $bsnap -Current ([pscustomobject]$snap) -TopNewCount $TopNewCount
    } catch { $diffError = 'baseline read/diff failed: ' + $_.Exception.Message }

    if ($diff) {
        $latest = [ordered]@{ ok = $true; at = $at; snapshotId = [string]$snap.snapshotId; file = $rel; commentCount = [int]$snap.commentCount; endReached = [bool]$snap.endReached; diff = $diff; diffError = $null }
        $e | Add-Member -NotePropertyName latest -NotePropertyValue $latest -Force
        $e | Add-Member -NotePropertyName status -NotePropertyValue 'done' -Force
        $e | Add-Member -NotePropertyName lastError -NotePropertyValue $null -Force
        return [ordered]@{ ok = $true; status = 'done'; item = [ordered]@{ id = [string]$e.id; bvid = $bv; ok = $true; snapshotId = [string]$snap.snapshotId; commentCount = [int]$snap.commentCount; newCount = [int]$diff.newCount; dueAt = [string]$e.dueAt; baselineOk = $true } }
    }

    # snapshot was saved as evidence, but without a baseline diff this is not done
    $latestBad = [ordered]@{ ok = $false; at = $at; snapshotId = [string]$snap.snapshotId; file = $rel; commentCount = [int]$snap.commentCount; endReached = [bool]$snap.endReached; diff = $null; diffError = $diffError }
    $e | Add-Member -NotePropertyName latest -NotePropertyValue $latestBad -Force
    $e | Add-Member -NotePropertyName status -NotePropertyValue 'failed' -Force
    $e | Add-Member -NotePropertyName lastError -NotePropertyValue ([string]$diffError) -Force
    return [ordered]@{ ok = $false; status = 'failed'; item = [ordered]@{ id = [string]$e.id; bvid = $bv; ok = $false; snapshotId = [string]$snap.snapshotId; error = [string]$diffError; dueAt = [string]$e.dueAt; baselineOk = $true } }
}
