#requires -version 5.1
<#
  signals.ps1 - read-only behavioral signal derivation over the local B archive
  (schema bili-signals/0.1).

  Why it exists: raw tables record what happened; presets answer one question
  each. This layer turns the raw event stream into per-video behavioral
  vectors plus an evidence tier (L0..L4), so future presets and AI consumers
  can re-weight the same facts without re-reading every table. Raw rows are
  never modified or rewritten.

  Sources (all read-only):
    history      DataRoot\<History>\YYYY-MM.jsonl      watch events
    watch-later  DataRoot\<History>\<watchLaterFile>   save-for-later marks
    favorites    DataRoot\<Fav>\<masterFile>           current membership
    extension    DataRoot\bili-impression-full-*.json  interaction events
                 (like / coin / favorite add or remove), or -ExportFile path;
                 -ExportFile none disables the lookup.

  Derived per video (bvid, case-sensitive):
    vector   completion, effective watch days, session clusters, loop
             suspicion, liked / coin / favorite / watch-later (ever vs now)
    grade    L0 exposure | L1 shallow | L2 effective watch | L3 expressed
             (like) | L4 invested (coin, favorite, cross-day revisit).
             L5 is reserved for personal marks and never assigned here.
    score    weighted points; weights are echoed in the envelope.

  Rules (v0.1):
    - watch sessions of one bvid are clustered per local day (UTC+08:00):
      a new session starts after more than SessionGapMin minutes, or when
      progress drops back by more than 15 seconds (a restart).
    - loopSuspected: some day has >= 3 sessions reaching >= FullCompletion.
      Soft flag: raw rows stay; watch points are halved (floor) and the
      revisit bonus is dropped, nothing else changes.
    - autoplayNoiseSuspected: some day has >= 3 sessions with completion
      <= 0.05 and that day's best completion is also <= 0.05.
    - daily completion is the best session completion of that day;
      effectiveWatchDays counts days whose best completion >= EffectiveCompletion.
    - completion unknown (no completion field and no usable duration) stays
      null: it never counts as 0 and never as watched.
    - interactions unknown (no export) stays null: absence of like/coin is
      not mistaken for "never happened".

  Pure read-only: no network, never writes inside DataRoot (OutFile guarded).

  NOTE: pure ASCII on purpose. Windows PowerShell 5.1 decodes BOM-less .ps1
  as GBK; one non-ASCII byte here would break parsing.
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 2000)]
    [int]$Top = 20,
    [ValidateRange(1, 240)]
    [int]$SessionGapMin = 30,
    [ValidateRange(0.01, 0.99)]
    [double]$EffectiveCompletion = 0.5,
    [ValidateRange(0.5, 1.0)]
    [double]$FullCompletion = 0.9,
    [string]$DataRoot = '',
    [string]$HistoryDir = '',
    [string]$FavDir = '',
    [string]$MasterFile = '',
    [string]$WatchLaterFile = '',
    [string]$ExportFile = '',
    [string]$OutFile = '',
    [switch]$Table,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
# --- encoding bootstrap -------------------------------------------------------
try {
    $script:OutEncoding = New-Object System.Text.UTF8Encoding($false)
    [Console]::OutputEncoding = $script:OutEncoding
    $OutputEncoding = $script:OutEncoding
} catch { }
# -----------------------------------------------------------------------------
$script:Inv = [System.Globalization.CultureInfo]::InvariantCulture
$script:Tz = [TimeSpan]::FromHours(8)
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
$script:Cmp = [System.StringComparer]::Ordinal

function Read-LinesShared {
    # Share the handle so a running collector is not blocked by a read.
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

function ConvertTo-Dto {
    # Bad input never throws: returns $null so callers can leave the value null.
    param([string]$Text)
    $s = ([string]$Text).Trim()
    if (-not $s) { return $null }
    try {
        if ($s -match '(Z|[+-]\d{2}:?\d{2})$') {
            return [DateTimeOffset]::Parse($s, $script:Inv).ToOffset($script:Tz)
        }
        $dt = [datetime]::MinValue
        $fmts = [string[]]@('yyyy-MM-dd HH:mm:ss', 'yyyy-MM-dd HH:mm', 'yyyy-MM-dd', 'yyyy-MM-ddTHH:mm:ss', 'yyyy-MM-ddTHH:mm')
        if ([datetime]::TryParseExact($s, $fmts, $script:Inv, [System.Globalization.DateTimeStyles]::None, [ref]$dt)) {
            return [DateTimeOffset]::new([datetime]::SpecifyKind($dt, [System.DateTimeKind]::Unspecified), $script:Tz)
        }
        return [DateTimeOffset]::Parse($s, $script:Inv).ToOffset($script:Tz)
    } catch {
        return $null
    }
}

function ConvertFrom-UnixSeconds {
    param($Value)
    try {
        if ($null -eq $Value) { return $null }
        $n = [long]$Value
        if ($n -le 0) { return $null }
        return [DateTimeOffset]::FromUnixTimeSeconds($n).ToOffset($script:Tz)
    } catch {
        return $null
    }
}

function ConvertFrom-UnixMilliseconds {
    param($Value)
    try {
        if ($null -eq $Value) { return $null }
        $n = [long]$Value
        if ($n -le 0) { return $null }
        return [DateTimeOffset]::FromUnixTimeMilliseconds($n).ToOffset($script:Tz)
    } catch {
        return $null
    }
}

function Format-Iso {
    param($Dto)
    if ($null -eq $Dto) { return $null }
    return $Dto.ToString("yyyy-MM-dd'T'HH:mm:sszzz", $script:Inv)
}

function Get-DirName {
    param($C, [string]$Key, [string]$Fallback)
    if ($C -and $C.Dirs) {
        $p = $C.Dirs.PSObject.Properties[$Key]
        if ($p -and $p.Value) { return [string]$p.Value }
    }
    return $Fallback
}

function Get-Text {
    param($C, [string]$Key, [string]$Fallback)
    if ($C -and $C.Text) {
        $p = $C.Text.PSObject.Properties[$Key]
        if ($p -and $p.Value) { return [string]$p.Value }
    }
    return $Fallback
}

function ConvertFrom-CodePoints {
    # Builds non-ASCII default file names without embedding non-ASCII bytes.
    param([int[]]$Codes)
    $sb = New-Object System.Text.StringBuilder
    foreach ($c in $Codes) { [void]$sb.Append([char]$c) }
    return $sb.ToString()
}

# --- config / data root ------------------------------------------------------
$Cfg = $null
$cfgPath = Join-Path $Root 'config.json'
if (Test-Path -LiteralPath $cfgPath) {
    try { $Cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $Cfg = $null }
}
if (-not $DataRoot) {
    if ($Cfg -and $Cfg.DataRoot) { $DataRoot = [string]$Cfg.DataRoot }
    else { Write-Output 'ERROR: config.json missing or has no DataRoot (or pass -DataRoot).'; exit 2 }
}
$defaultHistoryDir = ConvertFrom-CodePoints @(0x89C2, 0x770B, 0x8BB0, 0x5F55)
$defaultFavDir = ConvertFrom-CodePoints @(0x6536, 0x85CF, 0x5907, 0x4EFD)
if (-not $HistoryDir) { $HistoryDir = Get-DirName $Cfg 'History' $defaultHistoryDir }
if (-not $FavDir) { $FavDir = Get-DirName $Cfg 'Fav' $defaultFavDir }
if (-not $MasterFile) { $MasterFile = Get-Text $Cfg 'masterFile' ((ConvertFrom-CodePoints @(0x6536, 0x85CF, 0x603B, 0x8868)) + '.jsonl') }
if (-not $WatchLaterFile) { $WatchLaterFile = Get-Text $Cfg 'watchLaterFile' ((ConvertFrom-CodePoints @(0x7A0D, 0x540E, 0x89C2, 0x770B)) + '.jsonl') }

if (-not (Test-Path -LiteralPath $DataRoot)) {
    Write-Output ('ERROR: DataRoot not found: ' + $DataRoot); exit 2
}

# --- state -------------------------------------------------------------------
$script:Watch = New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList $script:Cmp
$script:extKnown = $false
$script:ev = @{ likeAdd = 0; likeRemove = 0; coinAdd = 0; coinRemove = 0; favoriteAdd = 0; favoriteRemove = 0; nonVideo = 0 }
$script:watchRows = 0
$script:skippedNonVideo = 0
$script:badLines = 0

function New-VideoNode {
    param([string]$Bvid)
    $dayMap = New-Object 'System.Collections.Generic.Dictionary[string,object]' -ArgumentList $script:Cmp
    return [pscustomobject]@{
        bvid          = $Bvid
        title         = ''
        author        = ''
        rows          = 0
        dayRows       = $dayMap
        likeAdds      = 0
        likeRemoves   = 0
        firstLikeAt   = $null
        lastLikeAt    = $null
        lastLikeAction = $null
        coinAdds      = 0
        coinRemoves   = 0
        coinTotal     = 0
        firstCoinAt   = $null
        lastCoinAt    = $null
        lastCoinAction = $null
        favAdds       = 0
        favRemoves    = 0
        firstFavAt    = $null
        lastFavAt     = $null
        lastFavAction = $null
        favFromMaster = $false
        favTime       = $null
        watchLater    = $false
        watchLaterAt  = $null
    }
}

function Get-VideoNode {
    param([string]$Bvid)
    if (-not $script:Watch.ContainsKey($Bvid)) { $script:Watch[$Bvid] = (New-VideoNode $Bvid) }
    return $script:Watch[$Bvid]
}

function Set-Title {
    param($Node, [string]$Title, [string]$Author)
    if ($Title -and $Title.Trim()) { $Node.title = $Title.Trim() }
    if ($Author -and $Author.Trim()) { $Node.author = $Author.Trim() }
}

# --- history -----------------------------------------------------------------
$histDirFull = Join-Path $DataRoot $HistoryDir
$histFiles = @()
if (Test-Path -LiteralPath $histDirFull) {
    $histFiles = @(Get-ChildItem -LiteralPath $histDirFull -Filter '*.jsonl' -File | Where-Object { $_.Name -match '^\d{4}-\d{2}\.jsonl$' } | Sort-Object Name)
}
foreach ($hf in $histFiles) {
    foreach ($ln in (Read-LinesShared $hf.FullName)) {
        if (-not $ln -or -not $ln.Trim()) { continue }
        try { $r = $ln | ConvertFrom-Json } catch { $script:badLines++; continue }
        $bv = [string]$r.bvid
        if (-not $bv -or $bv -notmatch '^BV') { $script:skippedNonVideo++; continue }
        $vt = 0L
        try { $vt = [long]$r.view_at } catch { $vt = 0 }
        $dto = ConvertFrom-UnixSeconds $vt
        if ($null -eq $dto) { $script:badLines++; continue }
        $v = Get-VideoNode $bv
        Set-Title $v ([string]$r.title) ([string]$r.author)
        $dur = 0.0
        try { if ($null -ne $r.duration) { $dur = [double]$r.duration } } catch { $dur = 0.0 }
        $prog = -1.0
        try { if ($null -ne $r.progress) { $prog = [double]$r.progress } } catch { $prog = -1.0 }
        $comp = $null
        $hasComp = $false
        if ($null -ne $r.completion -and "$($r.completion)" -ne '') {
            try { $comp = [double]$r.completion; $hasComp = $true } catch { $hasComp = $false }
        }
        if (-not $hasComp -and $dur -gt 0 -and $prog -ge 0) { $comp = $prog / $dur }
        if ($null -ne $comp) {
            if ($comp -lt 0) { $comp = $null }
            elseif ($comp -gt 1) { $comp = 1.0 }
        }
        $dayKey = $dto.ToString('yyyy-MM-dd', $script:Inv)
        if (-not $v.dayRows.ContainsKey($dayKey)) {
            $v.dayRows[$dayKey] = New-Object 'System.Collections.Generic.List[object]'
        }
        $list = $v.dayRows[$dayKey]
        $list.Add([pscustomobject]@{ at = $vt; progress = $prog; completion = $comp })
        $v.rows = $v.rows + 1
        $script:watchRows++
    }
}

# --- watch later -------------------------------------------------------------
$wlFull = Join-Path $histDirFull $WatchLaterFile
$wlRows = 0
if (Test-Path -LiteralPath $wlFull) {
    foreach ($ln in (Read-LinesShared $wlFull)) {
        if (-not $ln -or -not $ln.Trim()) { continue }
        try { $r = $ln | ConvertFrom-Json } catch { continue }
        $bv = [string]$r.bvid
        if (-not $bv -or $bv -notmatch '^BV') { continue }
        $v = Get-VideoNode $bv
        $wname = ''
        try { if ($r.owner -and $r.owner.name) { $wname = [string]$r.owner.name } } catch { $wname = '' }
        Set-Title $v ([string]$r.title) $wname
        $v.watchLater = $true
        $wlRows++
        try {
            if ($null -ne $r.add_at -and "$($r.add_at)" -ne '') {
                $ad = ConvertFrom-UnixSeconds ([long]$r.add_at)
                if ($null -ne $ad -and ($null -eq $v.watchLaterAt -or $ad -lt $v.watchLaterAt)) { $v.watchLaterAt = $ad }
            }
        } catch { }
    }
}

# --- favorites master --------------------------------------------------------
$masterFull = Join-Path (Join-Path $DataRoot $FavDir) $MasterFile
$masterRows = 0
if (Test-Path -LiteralPath $masterFull) {
    foreach ($ln in (Read-LinesShared $masterFull)) {
        if (-not $ln -or -not $ln.Trim()) { continue }
        try { $r = $ln | ConvertFrom-Json } catch { continue }
        $bv = [string]$r.bvid
        if (-not $bv -or $bv -notmatch '^BV') { continue }
        $v = Get-VideoNode $bv
        Set-Title $v ([string]$r.title) ([string]$r.upper)
        $v.favFromMaster = $true
        $masterRows++
        $ft = ConvertTo-Dto ([string]$r.fav_time)
        if ($null -ne $ft -and ($null -eq $v.favTime -or $ft -lt $v.favTime)) { $v.favTime = $ft }
    }
}

# --- extension export (interaction events) -----------------------------------
$expFull = ''
if ($ExportFile -eq 'none') {
    $expFull = ''
} elseif ($ExportFile) {
    if (Test-Path -LiteralPath $ExportFile) { $expFull = (Resolve-Path -LiteralPath $ExportFile).Path }
    else { Write-Output ('ERROR: -ExportFile not found: ' + $ExportFile); exit 2 }
} else {
    $cands = @(Get-ChildItem -LiteralPath $DataRoot -Filter 'bili-impression-full-*.json' -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime)
    if ($cands.Count -gt 0) { $expFull = $cands[$cands.Count - 1].FullName }
}
$expRows = 0
$expExportedAt = $null
if ($expFull) {
    try { $exp = [System.IO.File]::ReadAllText($expFull, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $exp = $null }
    if ($null -eq $exp) { Write-Output ('ERROR: cannot parse extension export: ' + $expFull); exit 2 }
    $script:extKnown = $true
    $expExportedAt = ConvertTo-Dto ([string]$exp.exportedAt)
    foreach ($e in @($exp.interactions)) {
        if ($null -eq $e) { continue }
        $bv = [string]$e.bvid
        if (-not $bv -or $bv -notmatch '^BV') { $script:ev.nonVideo++; continue }
        $type = ([string]$e.type).ToLowerInvariant()
        $action = ([string]$e.action).ToLowerInvariant()
        $at = 0L
        try { $at = [long]$e.at } catch { $at = 0 }
        if ($at -le 0) { continue }
        $v = Get-VideoNode $bv
        $expRows++
        if ($type -eq 'like') {
            if ($action -eq 'add') {
                $v.likeAdds++; $script:ev.likeAdd++
                if ($null -eq $v.firstLikeAt -or $at -lt $v.firstLikeAt) { $v.firstLikeAt = $at }
            } else {
                $v.likeRemoves++; $script:ev.likeRemove++
            }
            if ($null -eq $v.lastLikeAt -or $at -ge $v.lastLikeAt) { $v.lastLikeAt = $at; $v.lastLikeAction = $action }
        } elseif ($type -eq 'coin') {
            if ($action -eq 'add') {
                $mul = 1
                if ($null -ne $e.multiply) { try { $mul = [int]$e.multiply } catch { $mul = 1 } }
                if ($mul -lt 1) { $mul = 1 }
                $v.coinAdds++; $v.coinTotal = $v.coinTotal + $mul; $script:ev.coinAdd++
                if ($null -eq $v.firstCoinAt -or $at -lt $v.firstCoinAt) { $v.firstCoinAt = $at }
            } else {
                $v.coinRemoves++; $script:ev.coinRemove++
            }
            if ($null -eq $v.lastCoinAt -or $at -ge $v.lastCoinAt) { $v.lastCoinAt = $at; $v.lastCoinAction = $action }
        } elseif ($type -eq 'favorite') {
            if ($action -eq 'add') {
                $v.favAdds++; $script:ev.favoriteAdd++
                if ($null -eq $v.firstFavAt -or $at -lt $v.firstFavAt) { $v.firstFavAt = $at }
            } else {
                $v.favRemoves++; $script:ev.favoriteRemove++
            }
            if ($null -eq $v.lastFavAt -or $at -ge $v.lastFavAt) { $v.lastFavAt = $at; $v.lastFavAction = $action }
        }
    }
}

# --- derivation helpers ------------------------------------------------------
function Get-Sessions {
    # Collapses raw rows of one video (already limited to one local day) into
    # watch sessions. A new session begins after a gap > GapMin minutes or
    # when progress falls back by more than 15 seconds (a restart).
    param($Rows, [int]$GapMin)
    $sorted = @($Rows | Sort-Object { $_.at })
    $out = New-Object 'System.Collections.Generic.List[object]'
    $cur = $null
    foreach ($r in $sorted) {
        $fresh = $false
        if ($null -eq $cur) { $fresh = $true }
        else {
            $gapSec = [long]$r.at - [long]$cur.lastAt
            if ($gapSec -gt ([long]$GapMin * 60)) { $fresh = $true }
            elseif ([double]$r.progress -ge 0 -and [double]$cur.maxProgress -gt 0 -and [double]$r.progress -lt ([double]$cur.maxProgress - 15)) { $fresh = $true }
        }
        if ($fresh) {
            $cur = [pscustomobject]@{ startAt = [long]$r.at; lastAt = [long]$r.at; maxProgress = 0.0; maxCompletion = $null; rows = 0 }
            $out.Add($cur)
        }
        $cur.lastAt = [long]$r.at
        if ([double]$r.progress -gt [double]$cur.maxProgress) { $cur.maxProgress = [double]$r.progress }
        if ($null -ne $r.completion) {
            if ($null -eq $cur.maxCompletion -or [double]$r.completion -gt [double]$cur.maxCompletion) { $cur.maxCompletion = [double]$r.completion }
        }
        $cur.rows = [int]$cur.rows + 1
    }
    return ,$out
}

function Measure-Video {
    param($v)
    $effDays = 0
    $watchDays = $v.dayRows.Count
    $maxComp = $null
    $loop = $false
    $noise = $false
    $firstAt = $null
    $lastAt = $null
    $loopDays = @()
    $noiseDays = @()
    foreach ($k in @($v.dayRows.Keys)) {
        $rows = $v.dayRows[$k]
        foreach ($r in $rows) {
            if ($null -eq $firstAt -or [long]$r.at -lt [long]$firstAt) { $firstAt = [long]$r.at }
            if ($null -eq $lastAt -or [long]$r.at -gt [long]$lastAt) { $lastAt = [long]$r.at }
        }
        $ss = Get-Sessions $rows $SessionGapMin
        $dayMax = $null
        $fullN = 0
        $zeroN = 0
        foreach ($s in $ss) {
            if ($null -eq $s.maxCompletion) { continue }
            if ($null -eq $dayMax -or [double]$s.maxCompletion -gt $dayMax) { $dayMax = [double]$s.maxCompletion }
            if ([double]$s.maxCompletion -ge $FullCompletion) { $fullN++ }
            if ([double]$s.maxCompletion -le 0.05) { $zeroN++ }
        }
        if ($null -ne $dayMax) {
            if ($null -eq $maxComp -or $dayMax -gt $maxComp) { $maxComp = $dayMax }
            if ($dayMax -ge $EffectiveCompletion) { $effDays++ }
            if ($fullN -ge 3) { $loop = $true; $loopDays += $k }
            if ($zeroN -ge 3 -and $dayMax -le 0.05) { $noise = $true; $noiseDays += $k }
        }
    }

    # Interaction evidence is unknown (null) when no extension export was read.
    $likedEver = $null
    $likedNow = $null
    $coinEver = $null
    $coinTotal = $null
    if ($script:extKnown) {
        $likedEver = ($v.likeAdds -gt 0)
        if ($null -ne $v.lastLikeAction) { $likedNow = ($v.lastLikeAction -eq 'add') }
        $coinEver = ($v.coinAdds -gt 0)
        $coinTotal = $v.coinTotal
    }
    $favEver = $null
    if ($v.favFromMaster -or $v.favAdds -gt 0) { $favEver = $true }
    elseif ($script:extKnown) { $favEver = $false }
    $favNow = $null
    if ($v.favFromMaster) { $favNow = $true }
    elseif ($null -ne $v.lastFavAction) { $favNow = ($v.lastFavAction -eq 'add') }
    elseif ($script:extKnown) { $favNow = $false }

    $revisit = ($effDays -ge 2)
    $grade = 'L1'
    if (($coinEver -eq $true) -or ($favEver -eq $true) -or ($revisit -and -not $loop)) { $grade = 'L4' }
    elseif ($likedEver -eq $true) { $grade = 'L3' }
    elseif ($null -ne $maxComp -and $maxComp -ge $EffectiveCompletion) { $grade = 'L2' }
    elseif ($null -ne $maxComp -and $maxComp -lt 0.05) { $grade = 'L0' }

    $watchPoints = 0.0
    if ($null -ne $maxComp) {
        if ($maxComp -ge $FullCompletion) { $watchPoints = 3 }
        elseif ($maxComp -ge $EffectiveCompletion) { $watchPoints = 2 }
        elseif ($maxComp -ge 0.05) { $watchPoints = 1 }
    }
    $revisitBonus = 0
    if (-not $loop) { $revisitBonus = [math]::Min(2, [math]::Max(0, $effDays - 1)) }
    if ($loop) { $watchPoints = [math]::Floor($watchPoints / 2) }
    $score = $watchPoints + $revisitBonus
    if ($likedEver -eq $true) { $score += 2 }
    if ($favEver -eq $true) { $score += 3 }
    if ($coinEver -eq $true) { $score += 5 }
    if ($v.watchLater) { $score += 1 }
    $score = [int]$score

    # Compact scalar record: detailed vector objects with ISO timestamps are
    # built only for the top items (see ConvertTo-Item), which keeps the
    # 20k-video pass cheap on PowerShell 5.1.
    return [pscustomobject]@{
        bvid = $v.bvid; title = $v.title; author = $v.author; grade = $grade; score = $score
        watchRows = $v.rows; watchDays = $watchDays; effDays = $effDays; maxComp = $maxComp
        firstAt = $firstAt; lastAt = $lastAt
        loop = $loop; noise = $noise; loopDays = @($loopDays); noiseDays = @($noiseDays)
        revisit = $revisit
        likedEver = $likedEver; likedNow = $likedNow
        likeAdds = $v.likeAdds; likeRemoves = $v.likeRemoves; firstLikeAt = $v.firstLikeAt; lastLikeAt = $v.lastLikeAt
        coinEver = $coinEver; coinTotal = $coinTotal; coinAdds = $v.coinAdds; coinRemoves = $v.coinRemoves; lastCoinAt = $v.lastCoinAt
        favEver = $favEver; favNow = $favNow; favFromMaster = $v.favFromMaster; favAdds = $v.favAdds; favRemoves = $v.favRemoves; firstFavAt = $v.firstFavAt; favTime = $v.favTime
        watchLater = $v.watchLater; watchLaterAt = $v.watchLaterAt
    }
}

function ConvertTo-Item {
    # Detailed, JSON-facing item. Only called for the top-N records.
    param($m)
    $ext = $script:extKnown
    return [pscustomobject][ordered]@{
        bvid   = $m.bvid
        title  = $m.title
        author = $m.author
        grade  = $m.grade
        score  = $m.score
        vector = [pscustomobject][ordered]@{
            watchRows              = $m.watchRows
            watchDays              = $m.watchDays
            effectiveWatchDays     = $m.effDays
            maxCompletion          = $m.maxComp
            completionKnown        = ($null -ne $m.maxComp)
            firstViewAt            = (Format-Iso (ConvertFrom-UnixSeconds $m.firstAt))
            lastViewAt             = (Format-Iso (ConvertFrom-UnixSeconds $m.lastAt))
            revisit                = $m.revisit
            loopSuspected          = $m.loop
            loopDays               = @($m.loopDays)
            autoplayNoiseSuspected = $m.noise
            noiseDays              = @($m.noiseDays)
            likedEver              = $m.likedEver
            likedNow               = $m.likedNow
            likeAdds               = $(if ($ext) { $m.likeAdds } else { $null })
            likeRemoves            = $(if ($ext) { $m.likeRemoves } else { $null })
            firstLikedAt           = $(if ($ext) { Format-Iso (ConvertFrom-UnixMilliseconds $m.firstLikeAt) } else { $null })
            lastLikeEventAt        = $(if ($ext) { Format-Iso (ConvertFrom-UnixMilliseconds $m.lastLikeAt) } else { $null })
            coinEver               = $m.coinEver
            coinTotal              = $m.coinTotal
            coinAdds               = $(if ($ext) { $m.coinAdds } else { $null })
            coinRemoves            = $(if ($ext) { $m.coinRemoves } else { $null })
            lastCoinEventAt        = $(if ($ext) { Format-Iso (ConvertFrom-UnixMilliseconds $m.lastCoinAt) } else { $null })
            favoriteEver           = $m.favEver
            favoriteNow            = $m.favNow
            favoriteFromMaster     = $m.favFromMaster
            favoriteAdds           = $(if ($ext) { $m.favAdds } else { $null })
            favoriteRemoves        = $(if ($ext) { $m.favRemoves } else { $null })
            firstFavoriteEventAt   = $(if ($ext) { Format-Iso (ConvertFrom-UnixMilliseconds $m.firstFavAt) } else { $null })
            favTime                = (Format-Iso $m.favTime)
            watchLater             = $m.watchLater
            watchLaterAddedAt      = (Format-Iso $m.watchLaterAt)
        }
    }
}

# --- run ---------------------------------------------------------------------
$results = New-Object 'System.Collections.Generic.List[object]'
foreach ($k in @($script:Watch.Keys)) {
    $results.Add((Measure-Video $script:Watch[$k]))
}
$sorted = @($results | Sort-Object -Property @{ Expression = 'score'; Descending = $true }, @{ Expression = 'grade'; Descending = $true }, @{ Expression = 'bvid'; Descending = $false })

$gradeCounts = [ordered]@{ L0 = 0; L1 = 0; L2 = 0; L3 = 0; L4 = 0; L5 = 0 }
$nLoop = 0; $nNoise = 0; $nLiked = 0; $nCoin = 0; $nFav = 0; $nLater = 0; $nRevisit = 0
foreach ($m in $results) {
    $gradeCounts[$m.grade] = [int]$gradeCounts[$m.grade] + 1
    if ($m.loop) { $nLoop++ }
    if ($m.noise) { $nNoise++ }
    if ($m.likedEver -eq $true) { $nLiked++ }
    if ($m.coinEver -eq $true) { $nCoin++ }
    if ($m.favEver -eq $true) { $nFav++ }
    if ($m.watchLater) { $nLater++ }
    if ($m.revisit) { $nRevisit++ }
}

$sources = @()
$sources += [pscustomobject][ordered]@{ name = 'history'; path = $histDirFull; files = $histFiles.Count; rows = $script:watchRows; nonVideoRowsSkipped = $script:skippedNonVideo; badLines = $script:badLines }
$sources += [pscustomobject][ordered]@{ name = 'watch-later'; path = $wlFull; exists = (Test-Path -LiteralPath $wlFull); rows = $wlRows }
$sources += [pscustomobject][ordered]@{ name = 'favorites-master'; path = $masterFull; exists = (Test-Path -LiteralPath $masterFull); rows = $masterRows }
if ($script:extKnown) {
    $sources += [pscustomobject][ordered]@{ name = 'extension-interactions'; path = $expFull; exportedAt = (Format-Iso $expExportedAt); rows = $expRows; nonVideoSkipped = $script:ev.nonVideo }
}
else {
    $sources += [pscustomobject][ordered]@{ name = 'extension-interactions'; path = $null; exportedAt = $null; rows = 0; note = 'not read: no bili-impression-full-*.json found or -ExportFile none' }
}

$missing = @()
if (-not $script:extKnown) {
    $missing += [pscustomobject][ordered]@{
        signal = 'interactions (like / coin / favorite add|remove)'
        reason = 'no extension export (bili-impression-full-*.json) found in DataRoot, or lookup disabled with -ExportFile none'
        impact = 'likedEver, likedNow, coinEver, favoriteAdds/Removes stay null; grades and scores use watch, master favorites and watch-later only'
    }
}
$missingSignals = @(
    'watch context / entry source (feed preview, search, follow feed, favorites page) - not collected',
    'share events - not collected',
    'marks: read / star / note / personal tag (L5) - extension favmarks are not part of the export snapshot',
    'watch-later removal events - the local file is a snapshot, removals are invisible',
    'negative events (unlike, uncoin, unfavorite, remove-from-watch-later) are only known when an extension remove event exists; silence is not proof'
)

$warnings = @()
$warnings += 'loopSuspected is a soft flag: raw rows are kept untouched; it only halves (floor) watch points and drops the revisit bonus. autoplay noise is reported separately.'
if ($script:extKnown) {
    $warnings += ('extension export is a point-in-time snapshot (exportedAt=' + (Format-Iso $expExportedAt) + '); interaction events after it are not visible.')
    if ($null -eq $expExportedAt) { $warnings += 'extension export has no parseable exportedAt: snapshot freshness is unknown.' }
}
$warnings += 'completion unknown (null) is never treated as 0 or as watched; it yields L1 when nothing else is known.'
$warnings += 'L5 (personal knowledge asset) is reserved and never assigned: the marks layer is not collected yet.'
if ($script:watchRows -eq 0) { $warnings += 'no history rows were read: every grade comes from favorites / interactions only.' }

$summary = [pscustomobject][ordered]@{
    videos                       = $results.Count
    grades                       = [pscustomobject]$gradeCounts
    loopSuspected                = $nLoop
    autoplayNoiseSuspected       = $nNoise
    likedVideos                  = $nLiked
    coinVideos                   = $nCoin
    favoritedVideos              = $nFav
    watchLaterVideos             = $nLater
    revisitVideos                = $nRevisit
    interactionEvents            = [pscustomobject][ordered]@{
        likeAdd      = $script:ev.likeAdd
        likeRemove   = $script:ev.likeRemove
        coinAdd      = $script:ev.coinAdd
        coinRemove   = $script:ev.coinRemove
        favoriteAdd  = $script:ev.favoriteAdd
        favoriteRemove = $script:ev.favoriteRemove
    }
    interactionSignalsKnown      = $script:extKnown
    keyRule                      = 'bvid (case-sensitive, ^BV only)'
}

$coverage = [pscustomobject][ordered]@{
    watch            = 'known: local history rows (UTC+08:00 day buckets, sessions derived)'
    watchLater       = 'known: current local snapshot (add_at); removals unknown'
    favoriteMembership = 'known: favorite master snapshot; favorite removal unknown unless an extension remove event exists'
    interactions     = $(if ($script:extKnown) { 'known as captured events in the export (snapshot)' } else { 'unknown: no export read' })
    marks            = 'not-collected'
    entrySource      = 'not-collected'
    share            = 'not-collected'
}

$topItems = @()
$take = [math]::Min($Top, $sorted.Count)
for ($i = 0; $i -lt $take; $i++) { $topItems += (ConvertTo-Item $sorted[$i]) }

$envelope = [pscustomobject][ordered]@{
    schema       = 'bili-signals/0.1'
    generatedAt  = (Format-Iso ([DateTimeOffset]::Now.ToOffset($script:Tz)))
    params       = [pscustomobject][ordered]@{ sessionGapMin = $SessionGapMin; effectiveCompletion = $EffectiveCompletion; fullCompletion = $FullCompletion; lowCompletion = 0.05; loopMinSessions = 3 }
    weights      = [pscustomobject][ordered]@{
        watchBand      = [pscustomobject][ordered]@{ low = 1; effective = 2; full = 3 }
        revisitPerDay  = 1
        revisitCap     = 2
        like           = 2
        favorite       = 3
        coin           = 5
        watchLater     = 1
        loopSuspected  = 'watch points halved (floor); revisit bonus dropped'
    }
    sources      = @($sources)
    summary      = $summary
    coverage     = $coverage
    missingSignals = @($missingSignals)
    missing      = @($missing)
    warnings     = @($warnings)
    itemsTotal   = $results.Count
    items        = @($topItems)
}

$jsonText = $envelope | ConvertTo-Json -Depth 12

if ($OutFile) {
    $cmpI = [System.StringComparison]::OrdinalIgnoreCase
    $outFull = [System.IO.Path]::GetFullPath($OutFile)
    $dataFull = [System.IO.Path]::GetFullPath($DataRoot)
    $dataPrefix = $dataFull.TrimEnd('\') + '\'
    if ($outFull.Equals($dataFull.TrimEnd('\'), $cmpI) -or $outFull.StartsWith($dataPrefix, $cmpI)) {
        Write-Output 'ERROR: -OutFile must not point inside DataRoot (this layer is read-only).'; exit 2
    }
    $protected = New-Object 'System.Collections.Generic.List[string]'
    [void]$protected.Add([System.IO.Path]::GetFullPath($cfgPath))
    [void]$protected.Add([System.IO.Path]::GetFullPath($PSCommandPath))
    if (Test-Path -LiteralPath $masterFull) { [void]$protected.Add([System.IO.Path]::GetFullPath($masterFull)) }
    if (Test-Path -LiteralPath $wlFull) { [void]$protected.Add([System.IO.Path]::GetFullPath($wlFull)) }
    if ($expFull) { [void]$protected.Add([System.IO.Path]::GetFullPath($expFull)) }
    foreach ($hf in $histFiles) { [void]$protected.Add([System.IO.Path]::GetFullPath($hf.FullName)) }
    foreach ($pf in $protected) {
        if ($outFull.Equals([string]$pf, $cmpI)) { Write-Output ('ERROR: -OutFile would overwrite an input/config file: ' + $outFull); exit 2 }
    }
    $outParent = [System.IO.Path]::GetDirectoryName($outFull)
    if ($outParent -and -not (Test-Path -LiteralPath $outParent)) { New-Item -ItemType Directory -Force -Path $outParent | Out-Null }
    $tmpOut = Join-Path $outParent ('.signals-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($jsonText)
    try {
        [System.IO.File]::WriteAllBytes($tmpOut, $bytes)
        if ([System.IO.File]::Exists($outFull)) { [System.IO.File]::Replace($tmpOut, $outFull, [NullString]::Value) }
        else { [System.IO.File]::Move($tmpOut, $outFull) }
    } catch {
        try { if ([System.IO.File]::Exists($tmpOut)) { [System.IO.File]::Delete($tmpOut) } } catch { }
        throw
    }
}

if ($Table) {
    $s = $envelope.summary
    $g = $s.grades
    Write-Output ("[signals] " + $envelope.generatedAt + " videos=" + $s.videos + " grades L0=" + $g.L0 + " L1=" + $g.L1 + " L2=" + $g.L2 + " L3=" + $g.L3 + " L4=" + $g.L4 + " L5=" + $g.L5 + " loopSuspected=" + $s.loopSuspected + " autoplayNoise=" + $s.autoplayNoiseSuspected + " liked=" + $s.likedVideos + " coin=" + $s.coinVideos + " fav=" + $s.favoritedVideos + " later=" + $s.watchLaterVideos + " interactionsKnown=" + $s.interactionSignalsKnown)
    $rank = 0
    foreach ($it in $envelope.items) {
        $rank++
        $v = $it.vector
        $comp = '-'
        if ($null -ne $v.maxCompletion) { $comp = ([math]::Round($v.maxCompletion * 100, 0)).ToString($script:Inv) + '%' }
        $flags = ''
        if ($v.loopSuspected) { $flags += ' LOOP?' }
        if ($v.autoplayNoiseSuspected) { $flags += ' NOISE?' }
        $ex = [string]$it.title
        if ($ex.Length -gt 34) { $ex = $ex.Substring(0, 34) + '...' }
        $lk = '-'; if ($null -ne $v.likedEver) { if ($v.likedEver) { $lk = 'y' } else { $lk = 'n' } }
        $cn = '-'; if ($null -ne $v.coinEver) { if ($v.coinEver) { $cn = [string]$v.coinTotal } else { $cn = 'n' } }
        $fv = '-'; if ($null -ne $v.favoriteEver) { if ($v.favoriteEver) { $fv = 'y' } else { $fv = 'n' } }
        Write-Output ("#{0} {1} score={2} {3} | comp={4} effDays={5} rows={6}{7} | like={8} coin={9} fav={10} later={11} | {12}" -f $rank, $it.grade, $it.score, $it.bvid, $comp, $v.effectiveWatchDays, $v.watchRows, $flags, $lk, $cn, $fv, $(if ($v.watchLater) { 1 } else { 0 }), $ex)
    }
}
else {
    Write-Output $jsonText
}
