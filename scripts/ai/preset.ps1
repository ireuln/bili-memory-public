#requires -version 5.1
<#
  preset.ps1 - read-only product presets over the local Bilibili archive.

  Why it exists: raw jsonl tables are append-only and written for collection,
  not for answering the five product questions. This layer derives answers
  without writing anything back into DataRoot.

  Implemented presets (schema bili-preset/0.1):
    fav-folder-audit  - P3: per-folder counts, invalid rows, staleness and
                        low-quality proxy hints (folder names come from data;
                        no folder name is hard-coded here).
    weekly-topics     - P1: distinct videos per partition in a rolling window,
                        keywords from titles, trend vs the previous equal window,
                        and representative videos.
    up-profile        - P2: local footprint of one UP (mid / BV / name):
                        follow groups + special flag, watch footprint with
                        tag distribution, favorites footprint, sparse dynamics,
                        WatchUps uploads and article archive. A source with no
                        data yields null + reason in missing (never invented 0).
    collection-audit  - P3b: followed UGC seasons + followed favorites folders
                        from the local collections snapshot (collected.jsonl,
                        optional per-season detail snapshots). Flags invalid
                        (attr bit0 / state==1 / detail refusal), dormant by
                        mtime and empty; read-only, no network.
    special-follow-seat - P5: the special-follow seats (tag=special or
                        tagid=-10 in members.jsonl): last observed dynamic,
                        days since it, idle / missing / unobserved states from
                        per-UP dynamics snapshots + the dynamics archive,
                        vacate-candidate order and active candidate seats from
                        other groups. Thresholds -IdleDays / -MissingDays /
                        -CandidateDays; read-only, no network.

    delayed-revisit   - P4: delayed revisit report from the local revisit queue
                        (revisit.ps1 -Mark / -RunDue): due entries, ready
                        reports with new comment counts, hot new comments,
                        keyword changes and view/danmaku/fav deltas; read-only.

  All six planned presets are implemented here.

  Examples:
    .\scripts\ai\preset.ps1 -Preset fav-folder-audit -Json
    .\scripts\ai\preset.ps1 -Preset fav-folder-audit -Table
    .\scripts\ai\preset.ps1 -Preset weekly-topics -Window 7d -Top 8 -Json
    .\scripts\ai\preset.ps1 -Preset weekly-topics -Window "2026-12-18..2026-12-24" -Now "2026-12-25 01:00:00" -Json
    .\scripts\ai\preset.ps1 -Preset up-profile -Up 3546787105213021 -Table
    .\scripts\ai\preset.ps1 -Preset up-profile -Up "BV1xx411c7mD" -Json
    .\scripts\ai\preset.ps1 -Preset delayed-revisit -Now 2026-12-26T12:00:00+08:00 -Table

  Output: JSON envelope on stdout by default; -Table prints a readable summary;
  -OutFile writes the JSON envelope to a file (UTF-8, no BOM). Pure read-only:
  it never calls the network and never writes inside DataRoot.

  NOTE: pure ASCII on purpose. Windows PowerShell 5.1 decodes BOM-less .ps1 as
  GBK; one non-ASCII byte here would break parsing.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('fav-folder-audit', 'weekly-topics', 'up-profile', 'collection-audit', 'special-follow-seat', 'delayed-revisit')]
    [string]$Preset,
    [string]$Window = '7d',
    [string]$Up = '',
    [string]$Now = '',
    [ValidateRange(1, 50)]
    [int]$Top = 8,
    [ValidateRange(1, 20)]
    [int]$Examples = 3,
    [ValidateRange(1, 50)]
    [int]$Samples = 5,
    [ValidateRange(1, 3650)]
    [int]$StaleDays = 180,
    [ValidateRange(1, 3650)]
    [int]$IdleDays = 30,
    [ValidateRange(1, 3650)]
    [int]$MissingDays = 90,
    [ValidateRange(1, 3650)]
    [int]$CandidateDays = 30,
    [string]$Folder = '',
    [string]$DataRoot = '',
    [string]$FavDir = '',
    [string]$HistoryDir = '',
    [string]$MasterFile = '',
    [string]$FollowDir = '',
    [string]$DynamicDir = '',
    [string]$WatchUpDir = '',
    [string]$ExportDir = '',
    [string]$CollectionDir = '',
    [string]$RevisitDir = '',
    [string]$ConfigFile = '',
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
    # Bad input never throws: returns $null so callers can leave the value null
    # (the contract forbids inventing 0 or a fake date for missing fields).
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

function ConvertTo-FolderIso {
    # Archive local time text -> ISO with +08:00. Returns $null for empty/bad.
    param([string]$Text)
    if (-not $Text) { return $null }
    $s = $Text.Trim()
    if (-not $s) { return $null }
    $d = ConvertTo-Dto $s
    if ($null -eq $d) { return $null }
    return (Format-Iso $d)
}

function Get-DaysSince {
    param($NowDto, $Dto)
    if ($null -eq $Dto) { return $null }
    $days = ($NowDto - $Dto).TotalDays
    if ($days -lt 0) { $days = 0 }
    return [int][math]::Floor($days)
}

function ConvertTo-IdText {
    # JSON numbers for mids may arrive as Int32/Int64/Double; compare ids as
    # invariant decimal text (never via locale formatting).
    param($Value)
    if ($null -eq $Value) { return '' }
    if ($Value -is [string]) { return $Value.Trim() }
    try { return ([long]$Value).ToString([System.Globalization.CultureInfo]::InvariantCulture) } catch { return ([string]$Value).Trim() }
}

# --- config / data root ------------------------------------------------------
$Cfg = $null
$cfgPath = Join-Path $Root 'config.json'
if ($ConfigFile) {
    $cf = $ConfigFile
    if (-not [System.IO.Path]::IsPathRooted($cf)) { $cf = Join-Path (Get-Location).Path $cf }
    $cfgPath = [System.IO.Path]::GetFullPath($cf)
}
if (Test-Path -LiteralPath $cfgPath) {
    try { $Cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $Cfg = $null }
}
if (-not $DataRoot) {
    if ($Cfg -and $Cfg.DataRoot) { $DataRoot = [string]$Cfg.DataRoot }
    else { Write-Output 'ERROR: config.json missing or has no DataRoot (or pass -DataRoot).'; exit 2 }
}
if (-not $FavDir) { $FavDir = Get-DirName $Cfg 'Fav' 'favorites' }
if (-not $HistoryDir) { $HistoryDir = Get-DirName $Cfg 'History' 'history' }
if (-not $MasterFile) { $MasterFile = Get-Text $Cfg 'masterFile' 'favorites-master.jsonl' }
if (-not $FollowDir) { $FollowDir = Get-DirName $Cfg 'Follow' 'follows' }
if (-not $DynamicDir) { $DynamicDir = Get-DirName $Cfg 'Dynamic' 'dynamics' }
if (-not $WatchUpDir) { $WatchUpDir = Get-DirName $Cfg 'WatchUp' 'up-updates' }
if (-not $ExportDir) { $ExportDir = Get-DirName $Cfg 'Export' 'export' }
if (-not $CollectionDir) { $CollectionDir = Get-DirName $Cfg 'Collections' ([string][char]0x5408 + [char]0x96c6) }
if (-not $RevisitDir) { $RevisitDir = Get-DirName $Cfg 'Revisit' ([string][char]0x5ef6 + [char]0x65f6 + [char]0x56de + [char]0x770b) }

$nowDto = $null
if ($Now) { $nowDto = ConvertTo-Dto $Now } else { $nowDto = [DateTimeOffset]::Now.ToOffset($script:Tz) }
if ($null -eq $nowDto) { Write-Output 'ERROR: invalid -Now value.'; exit 2 }
$generatedAt = Format-Iso $nowDto

# ============================================================================
#  P3  fav-folder-audit
# ============================================================================
function Invoke-FavFolderAudit {
    $masterPath = Join-Path (Join-Path $DataRoot $FavDir) $MasterFile
    if (-not (Test-Path -LiteralPath $masterPath)) { throw ("favorites master table not found: " + $masterPath) }

    $script:FolderStates = @{}
    $distinctBvid = New-Object 'System.Collections.Generic.HashSet[string]'
    $invalidKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    $lqKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    $invKnownKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    $invUnknownKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    $totalRows = 0
    $badLines = 0
    $multiFolderRows = 0
    $membershipTotal = 0
    $statsMissing = 0
    $maxStatsAtDto = $null
    $maxLastSeenDto = $null
    $maxFavDto = $null
    $favTimeMissing = 0
    $keyFallbackRows = 0

    foreach ($line in (Read-LinesShared $masterPath)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $r = $null
        try { $r = $line | ConvertFrom-Json } catch { $badLines++; continue }
        if ($null -eq $r) { $badLines++; continue }
        $totalRows++
        $bvid = [string]$r.bvid
        $vidKey = $bvid
        if (-not $vidKey) { $vidKey = 'row:' + [string]$totalRows; $keyFallbackRows++ }
        [void]$distinctBvid.Add($vidKey)

        $primaryFolder = [string]$r.folder
        $primaryId = [string]$r.folder_id
        $inv = ($r.invalid -eq $true)
        $known = ($r.invalid_known -eq $true)
        if ($inv) {
            [void]$invalidKeys.Add($vidKey)
            if ($known) { [void]$invKnownKeys.Add($vidKey) } else { [void]$invUnknownKeys.Add($vidKey) }
        }

        $fl = New-Object System.Collections.ArrayList
        if ($r.folders) {
            foreach ($x in @($r.folders)) { $sx = [string]$x; if ($sx) { [void]$fl.Add($sx) } }
        }
        if ($fl.Count -eq 0) {
            if ($primaryFolder) { [void]$fl.Add($primaryFolder) }
        }
        elseif ($primaryFolder -and (-not $fl.Contains($primaryFolder))) {
            [void]$fl.Insert(0, $primaryFolder)
        }
        $uniq = @($fl | Select-Object -Unique)
        if ($uniq.Count -gt 1) { $multiFolderRows++ }

        $favDto = $null
        if ($null -ne $r.fav_time) {
            try { $favDto = ConvertFrom-UnixSeconds ([long]$r.fav_time) } catch { $favDto = $null }
        }
        if ($null -eq $favDto) { $favTimeMissing++ }
        elseif ($null -eq $maxFavDto -or $favDto -gt $maxFavDto) { $maxFavDto = $favDto }

        $invalidSinceDto = ConvertTo-Dto ([string]$r.invalid_since)
        $statsDto = ConvertTo-Dto ([string]$r.stats_at)
        if ($null -ne $statsDto -and ($null -eq $maxStatsAtDto -or $statsDto -gt $maxStatsAtDto)) { $maxStatsAtDto = $statsDto }
        $lastSeenDto = ConvertTo-Dto ([string]$r.last_seen)
        if ($null -ne $lastSeenDto -and ($null -eq $maxLastSeenDto -or $lastSeenDto -gt $maxLastSeenDto)) { $maxLastSeenDto = $lastSeenDto }

        $hasStats = $false
        $shortDur = $false; $lowPlay = $false; $lowRatio = $false
        $dur = [long]0; $play = [long](-1); $favc = [long]0
        if ([string]$r.stats_at) {
            $hasStats = $true
            if ($null -ne $r.duration) { try { $dur = [long]$r.duration } catch { $dur = [long]0 } }
            if ($null -ne $r.play) { try { $play = [long]$r.play } catch { $play = [long](-1) } }
            $shortDur = ($dur -gt 0 -and $dur -lt 30)
            $lowPlay = ($play -ge 0 -and $play -lt 1000)
            # fav_count/play only when fav_count is actually present: a missing
            # fav_count must not be read as 0 and inflate the low-quality hint.
            if ($null -ne $r.fav_count) {
                try { $favc = [long]$r.fav_count } catch { $favc = [long]0 }
                $lowRatio = ($play -gt 0 -and ($favc / [double]$play) -lt 0.01)
            }
            $hits = 0
            if ($shortDur) { $hits++ }
            if ($lowPlay) { $hits++ }
            if ($lowRatio) { $hits++ }
            if ($hits -ge 2) { [void]$lqKeys.Add($vidKey) }
        } else {
            $statsMissing++
        }

        foreach ($fname in $uniq) {
            if (-not $script:FolderStates.ContainsKey($fname)) {
                $script:FolderStates[$fname] = [pscustomobject]@{
                    folder = $fname; folderId = ''; videos = 0; primaryRows = 0
                    invalid = 0; invalidKnown = 0; invalidUnknown = 0
                    vset = (New-Object 'System.Collections.Generic.HashSet[string]')
                    invset = (New-Object 'System.Collections.Generic.HashSet[string]')
                    invKnownSet = (New-Object 'System.Collections.Generic.HashSet[string]')
                    invUnknownSet = (New-Object 'System.Collections.Generic.HashSet[string]')
                    lqset = (New-Object 'System.Collections.Generic.HashSet[string]')
                    maxFav = $null; maxInvalidKnownAt = $null; maxInvalidObservedAt = $null; maxStatsAt = $null; statsRows = 0
                    qShort = 0; qLowPlay = 0; qLowRatio = 0; lowQuality = 0
                    samples = (New-Object System.Collections.ArrayList)
                }
            }
            $st = $script:FolderStates[$fname]
            if (-not $st.folderId -and $primaryId -and $fname -eq $primaryFolder) { $st.folderId = $primaryId }
            if ($st.vset.Add($vidKey)) { $st.videos++; $membershipTotal++ }
            if ($fname -eq $primaryFolder) { $st.primaryRows++ }
            if ($inv) {
                if ($st.invset.Add($vidKey)) { $st.invalid++ }
                if ($known) {
                    if ($st.invKnownSet.Add($vidKey)) { $st.invalidKnown++ }
                } else {
                    if ($st.invUnknownSet.Add($vidKey)) { $st.invalidUnknown++ }
                }
                if ($null -ne $invalidSinceDto) {
                    # Observed time is kept regardless of trust; the trustworthy
                    # removal-time estimate is only updated when invalid_known=true.
                    if ($null -eq $st.maxInvalidObservedAt -or $invalidSinceDto -gt $st.maxInvalidObservedAt) { $st.maxInvalidObservedAt = $invalidSinceDto }
                    if ($known -and ($null -eq $st.maxInvalidKnownAt -or $invalidSinceDto -gt $st.maxInvalidKnownAt)) { $st.maxInvalidKnownAt = $invalidSinceDto }
                }
            }
            if ($null -ne $favDto -and ($null -eq $st.maxFav -or $favDto -gt $st.maxFav)) { $st.maxFav = $favDto }
            if ($hasStats) {
                $st.statsRows++
                if ($null -ne $statsDto -and ($null -eq $st.maxStatsAt -or $statsDto -gt $st.maxStatsAt)) { $st.maxStatsAt = $statsDto }
                if ($shortDur) { $st.qShort++ }
                if ($lowPlay) { $st.qLowPlay++ }
                if ($lowRatio) { $st.qLowRatio++ }
            }
            $reasons = New-Object System.Collections.ArrayList
            $isLow = $false
            if ($hasStats) {
                $hits = 0
                if ($shortDur) { $hits++; [void]$reasons.Add('short-duration') }
                if ($lowPlay) { $hits++; [void]$reasons.Add('low-play') }
                if ($lowRatio) { $hits++; [void]$reasons.Add('low-fav-ratio') }
                if ($hits -ge 2) { $isLow = $true }
            }
            if ($isLow) {
                if ($st.lqset.Add($vidKey)) { $st.lowQuality++ }
            }
            if ($inv -or $isLow) {
                $rs = @()
                if ($inv) { $rs += 'invalid' }
                $rs += @($reasons)
                [void]$st.samples.Add([pscustomobject]@{
                    bvid = $bvid; title = [string]$r.title
                    reasons = @($rs)
                    action = $(if ($inv) { 'cancel-favorite' } else { 'review-low-quality' })
                })
            }
        }
    }

    $totalInvalid = $invalidKeys.Count
    $lowQualityRows = $lqKeys.Count
    $knownInvalid = $invKnownKeys.Count
    $unknownInvalid = $invUnknownKeys.Count

    $items = New-Object System.Collections.ArrayList
    $staleFolders = 0
    $knownFolders = @($script:FolderStates.Keys | Sort-Object)
    foreach ($fname in $knownFolders) {
        $st = $script:FolderStates[$fname]
        $latestFavDto = $st.maxFav
        $latestFavIso = Format-Iso $latestFavDto
        $daysSinceFav = Get-DaysSince $nowDto $latestFavDto
        $latestInvDto = $st.maxInvalidKnownAt
        $latestInvObsDto = $st.maxInvalidObservedAt
        $latestInvIso = Format-Iso $latestInvDto
        $latestInvObsIso = Format-Iso $latestInvObsDto
        $daysSinceInv = Get-DaysSince $nowDto $latestInvDto
        $daysSinceInvObs = Get-DaysSince $nowDto $latestInvObsDto
        $stale = ($null -ne $daysSinceFav -and $daysSinceFav -ge $StaleDays)
        if ($stale) { $staleFolders++ }
        $actions = New-Object System.Collections.ArrayList
        if ($st.invalid -gt 0) { [void]$actions.Add('review-invalid') }
        if ($stale) { [void]$actions.Add('review-folder-staleness') }
        if ($st.lowQuality -gt 0) { [void]$actions.Add('review-low-quality') }
        if ($actions.Count -eq 0) { [void]$actions.Add('keep') }

        $invRate = 0
        if ($st.videos -gt 0) { $invRate = [math]::Round($st.invalid / [double]$st.videos, 4) }

        # Invalid candidates first (lowest bvid order), then low-quality hints.
        $sortedSamples = @($st.samples | Sort-Object @{Expression = { if (@($_.reasons) -contains 'invalid') { 0 } else { 1 } }}, @{Expression = { $_.bvid }})
        $sampleOut = New-Object System.Collections.ArrayList
        foreach ($s in ($sortedSamples | Select-Object -First $Samples)) {
            [void]$sampleOut.Add([ordered]@{
                bvid = $s.bvid; title = $s.title; reasons = @($s.reasons); action = $s.action
            })
        }

        if ($Folder -and ($st.folder -ne $Folder)) { continue }

        [void]$items.Add([ordered]@{
            id = ('folder:' + $st.folderId)
            folderId = $st.folderId
            folder = $st.folder
            videos = $st.videos
            primaryRows = $st.primaryRows
            invalid = $st.invalid
            invalidRate = $invRate
            invalidTimeKnown = $st.invalidKnown
            invalidTimeUnknown = $st.invalidUnknown
            latestFavAt = $latestFavIso
            daysSinceLatestFav = $daysSinceFav
            latestInvalidAt = $latestInvIso
            daysSinceLatestInvalid = $daysSinceInv
            latestInvalidObservedAt = $latestInvObsIso
            daysSinceLatestInvalidObserved = $daysSinceInvObs
            statsAsOf = (Format-Iso $st.maxStatsAt)
            statsRows = $st.statsRows
            lowQualityProxy = $st.lowQuality
            qualityProxyCounts = [ordered]@{ shortDuration = $st.qShort; lowPlay = $st.qLowPlay; lowFavRatio = $st.qLowRatio }
            stale = $stale
            suggestedActions = @($actions)
            cleanupSamples = @($sampleOut)
            sources = @(($FavDir + '\' + $MasterFile))
        })
    }

    if ($Folder -and $items.Count -eq 0) { throw ("folder not found: " + $Folder) }
    $sortedItems = @($items | Sort-Object @{Expression = { $_.invalid }; Descending = $true }, @{Expression = { $_.videos }; Descending = $true }, @{Expression = { $_.folder }})

    # Row-level totals (unique videos) vs membership totals (a video in several
    # folders counts once per folder). Both are reported so the two never look
    # like a mismatch.
    $membershipInvalid = 0
    $membershipLq = 0
    foreach ($fn in $knownFolders) {
        $membershipInvalid += [int]$script:FolderStates[$fn].invalid
        $membershipLq += [int]$script:FolderStates[$fn].lowQuality
    }

    $invRateAll = 0
    if ($distinctBvid.Count -gt 0) { $invRateAll = [math]::Round($totalInvalid / [double]$distinctBvid.Count, 4) }

    $missing = @()
    $missing += [ordered]@{ field = 'lowQualitySignal.stats'; reason = 'stats_at is empty: play/fav_count snapshot absent, quality proxies not evaluated'; affected = $statsMissing }
    $missing += [ordered]@{ field = 'invalidTime'; reason = 'invalid_known is not true: invalid_since is first observation time, not a trustworthy removal time'; affected = $unknownInvalid }
    if ($favTimeMissing -gt 0) {
        $missing += [ordered]@{ field = 'favTime'; reason = 'fav_time is null or not a positive unix timestamp; the folder latest-favorite recency cannot use these rows'; affected = $favTimeMissing }
    }
    $missing += [ordered]@{ field = 'folderCapacity'; reason = 'Bilibili folder capacity limit is not in local data'; affected = $knownFolders.Count }

    $warnings = @(
        'invalid_since is the first time the collector observed invalid=true, not the platform removal time. It is only a trustworthy removal-time estimate when invalid_known=true.',
        'latestInvalidAt/daysSinceLatestInvalid use invalid_known=true rows only (null when none). latestInvalidObservedAt/daysSinceLatestInvalidObserved are the latest first-observed time across all invalid rows regardless of trust.',
        'low-quality proxies are hints only (>=2 of: duration<30s, play<1000, fav_count/play<0.01; the ratio is evaluated only when fav_count is present, among rows with a stats snapshot); they are not verdicts.',
        'read-only preset: suggested actions are not applied to Bilibili.',
        'folder membership uses folders[] when present, falling back to folder; rows without folders[] still count in that mask.',
        'stats_at snapshot time differs per row; counts are point-in-time observations.'
    )
    if ($badLines -gt 0) { $warnings += ('malformed json lines skipped: ' + $badLines) }
    if ($multiFolderRows -gt 0) { $warnings += ('rows with more than one folder membership: ' + $multiFolderRows + ' (membership total ' + $membershipTotal + ' vs distinct bvid ' + $totalRows + ')') }
    if ($multiFolderRows -gt 0) { $warnings += ('summary.invalid/lowQualityProxy count distinct video keys across the master table; sum(items.*) counts per-folder memberships and can be larger: invalid ' + $totalInvalid + '->' + $membershipInvalid + ', lowQualityProxy ' + $lowQualityRows + '->' + $membershipLq) }

    $summary = [ordered]@{
        folders = $knownFolders.Count
        returned = $sortedItems.Count
        rawRows = $totalRows
        distinctBvid = $distinctBvid.Count
        invalid = $totalInvalid
        invalidRate = $invRateAll
        invalidTimeKnown = $knownInvalid
        invalidTimeUnknown = $unknownInvalid
        invalidMembership = $membershipInvalid
        multiFolderRows = $multiFolderRows
        membershipTotal = $membershipTotal
        staleFolders = $staleFolders
        lowQualityProxy = $lowQualityRows
        lowQualityProxyMembership = $membershipLq
        statsMissingRows = $statsMissing
        favTimeMissingRows = $favTimeMissing
        staleDays = $StaleDays
        rule = 'videos=distinct video keys per folder membership (folders[] else folder); per-folder invalid/lowQualityProxy count distinct member keys; summary.invalid/lowQualityProxy count distinct keys across master rows; summary.*Membership sum per-folder counts.'
    }

    $envelope = [ordered]@{
        schema = 'bili-preset/0.1'
        preset = 'fav-folder-audit'
        generatedAt = $generatedAt
        window = [ordered]@{ from = $null; to = $null; tz = 'Asia/Shanghai' }
        dataAsOf = [ordered]@{
            fav = (Format-Iso $maxStatsAtDto)
            favLastSeen = (Format-Iso $maxLastSeenDto)
            heat = (Format-Iso $maxStatsAtDto)
        }
        denominator = [ordered]@{
            unit = 'video-key'; rawRows = $totalRows; afterDedup = $distinctBvid.Count
            keyRule = 'bvid; empty bvid falls back to row:<n>'; keyFallbackRows = $keyFallbackRows
        }
        summary = $summary
        items = @($sortedItems)
        missing = @($missing)
        warnings = @($warnings)
        provenance = @(($FavDir + '\' + $MasterFile))
    }
    return $envelope
}

# ============================================================================
#  P1  weekly-topics
# ============================================================================
$script:StopPairs = @(
    @(0x4EC0, 0x4E48), @(0x600E, 0x4E48), @(0x8FD9, 0x4E2A), @(0x90A3, 0x4E2A), @(0x6211, 0x4EEC),
    @(0x4F60, 0x4EEC), @(0x4ED6, 0x4EEC), @(0x53EF, 0x4EE5), @(0x4E0D, 0x662F), @(0x6CA1, 0x6709),
    @(0x4E00, 0x4E2A), @(0x5C31, 0x662F), @(0x8FD8, 0x662F), @(0x81EA, 0x5DF1), @(0x73B0, 0x5728),
    @(0x77E5, 0x9053), @(0x89C9, 0x5F97), @(0x56E0, 0x4E3A), @(0x6240, 0x4EE5), @(0x5982, 0x679C),
    @(0x4F46, 0x662F), @(0x7136, 0x540E), @(0x771F, 0x7684), @(0x8FD9, 0x6837), @(0x90A3, 0x6837),
    @(0x65F6, 0x5019), @(0x4E1C, 0x897F), @(0x95EE, 0x9898), @(0x89C6, 0x9891), @(0x7B2C, 0x4E00),
    @(0x6700, 0x540E), @(0x8D77, 0x6765), @(0x51FA, 0x6765), @(0x7684, 0x662F), @(0x662F, 0x4E0D),
    @(0x6211, 0x7684), @(0x4F60, 0x7684), @(0x4ED6, 0x7684), @(0x8FD8, 0x6CA1), @(0x4E5F, 0x6CA1)
)
$script:StopTerms = New-Object 'System.Collections.Generic.HashSet[string]'
foreach ($p in $script:StopPairs) {
    [void]$script:StopTerms.Add((-join ([char]$p[0], [char]$p[1])))
}
[void]$script:StopTerms.Add((-join @([char]0x4E3A, [char]0x4EC0, [char]0x4E48)))  # wei-shen-me

function Get-TitleTerms {
    param([string]$Title)
    $terms = New-Object 'System.Collections.Generic.HashSet[string]'
    if ([string]::IsNullOrWhiteSpace($Title)) { return ,$terms }
    $s = $Title.ToLowerInvariant()
    foreach ($m in [regex]::Matches($s, '[a-z][a-z0-9+#._-]+')) {
        $t = $m.Value.TrimEnd('._-')
        if ($t.Length -ge 2 -and -not $script:StopTerms.Contains($t)) { [void]$terms.Add($t) }
    }
    foreach ($m in [regex]::Matches($s, '[\u4e00-\u9fff]+')) {
        $run = $m.Value
        $n = $run.Length
        if ($n -lt 2) { continue }
        # 2..5-grams: longer phrases score higher than their fragments, and the
        # selection step drops overlapping fragments (longer phrase wins).
        for ($k = 2; $k -le 5; $k++) {
            if ($n -lt $k) { continue }
            for ($i = 0; $i -le ($n - $k); $i++) {
                $g = $run.Substring($i, $k)
                if (-not $script:StopTerms.Contains($g)) { [void]$terms.Add($g) }
            }
        }
    }
    return ,$terms
}

function Invoke-WeeklyTopics {
    $dir = Join-Path $DataRoot $HistoryDir
    if (-not (Test-Path -LiteralPath $dir)) { throw ("history directory not found: " + $dir) }
    # Only YYYY-MM.jsonl month tables; sibling files such as the watch-later
    # list live in the same directory and have no view_at field.
    $files = @(Get-ChildItem -LiteralPath $dir -Filter '*.jsonl' -File | Where-Object { $_.Name -match '^\d{4}-\d{2}\.jsonl$' } | Sort-Object Name)
    if ($files.Count -eq 0) { throw ("no history month files (YYYY-MM.jsonl) in: " + $dir) }

    # --- window -------------------------------------------------------------
    $win = ([string]$Window).Trim()
    $fromDto = $null; $toDto = $null; $winKind = ''
    if ($win -match '^(\d+)d$') {
        $n = [int]$Matches[1]
        if ($n -le 0) { throw 'window days must be > 0' }
        $toDto = $nowDto
        $fromDto = $nowDto.AddDays(-1 * $n)
        $winKind = 'rolling'
    }
    elseif ($win -match '^(.+?)\.\.(.+?)$') {
        $a = $Matches[1].Trim(); $b = $Matches[2].Trim()
        $fromDto = ConvertTo-Dto $a
        $toDto = ConvertTo-Dto $b
        if ($b -match '^\d{4}-\d{2}-\d{2}$') { $toDto = $toDto.AddDays(1) }
        $winKind = 'explicit'
        if ($toDto -le $fromDto) { throw 'window end must be after window start' }
    }
    else { throw ("unsupported -Window format: " + $win + " (use 7d or from..to)") }
    $span = $toDto - $fromDto
    $prevToDto = $fromDto
    $prevFromDto = $fromDto - $span
    if ($fromDto.ToUnixTimeSeconds() -lt 0) { throw 'window start is before 1970' }
    $fromUnix = $fromDto.ToUnixTimeSeconds()
    $toUnix = $toDto.ToUnixTimeSeconds()
    $prevFromUnix = $prevFromDto.ToUnixTimeSeconds()
    $prevToUnix = $prevToDto.ToUnixTimeSeconds()

    # --- load history -------------------------------------------------------
    $rows = New-Object System.Collections.ArrayList
    $provenance = New-Object System.Collections.ArrayList
    $badLines = 0
    $seq = 0
    $maxTs = [long]0
    $keyFallbackRows = 0
    $distinctAll = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($f in $files) {
        [void]$provenance.Add(($HistoryDir + '\' + $f.Name))
        foreach ($line in (Read-LinesShared $f.FullName)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $o = $null
            try { $o = $line | ConvertFrom-Json } catch { $badLines++; continue }
            if ($null -eq $o) { $badLines++; continue }
            $seq++
            $ts = [long]0
            if ($null -ne $o.view_at) { try { $ts = [long]$o.view_at } catch { $badLines++; continue } }
            if ($ts -gt 100000000000) { $ts = [long][math]::Floor($ts / 1000.0) }
            if ($ts -lt 1 -or $ts -gt 4102444800) { $badLines++; continue }
            $key = [string]$o.bvid
            $keyFallback = $false
            if (-not $key) {
                if ($null -ne $o.aid -and [string]$o.aid -ne '') { $key = 'aid:' + [string]$o.aid }
                else { $key = 'row:' + [string]$seq }
                $keyFallback = $true
            }
            if ($keyFallback) { $keyFallbackRows++ }
            $tag = [string]$o.tag
            if (-not $tag) { $tag = '<empty>' }
            $comp = $null
            $compDerived = $false
            if ($null -ne $o.completion) { try { $comp = [double]$o.completion } catch { $comp = $null } }
            if ($null -eq $comp -and $null -ne $o.progress -and $null -ne $o.duration) {
                # v1 contract: older rows may lack completion; derive from
                # progress/duration only when both are numeric and progress>0.
                $pg = 0.0; $du = 0.0
                try { $pg = [double]$o.progress; $du = [double]$o.duration } catch { $pg = 0.0; $du = 0.0 }
                if ($du -gt 0 -and $pg -gt 0) {
                    $v = $pg / $du
                    if ($v -lt 0) { $v = 0.0 }
                    if ($v -gt 1) { $v = 1.0 }
                    $comp = [math]::Round($v, 4)
                    $compDerived = $true
                }
            }
            if ($null -ne $comp) {
                if ($comp -lt 0) { $comp = 0.0 }
                if ($comp -gt 1) { $comp = 1.0 }
            }
            $dto = [DateTimeOffset]::FromUnixTimeSeconds($ts).ToOffset($script:Tz)
            [void]$rows.Add([pscustomobject]@{
                ts = $ts; viewAt = (Format-Iso $dto); key = $key; bvid = [string]$o.bvid; aid = $o.aid
                tag = $tag; title = [string]$o.title; author = [string]$o.author; authorMid = $o.author_mid
                duration = $o.duration; completion = $comp; compDerived = $compDerived; src = $f.Name
            })
            if ($ts -gt $maxTs) { $maxTs = $ts }
            [void]$distinctAll.Add($key)
        }
    }

    # --- select windows -----------------------------------------------------
    $cur = @($rows | Where-Object { $_.ts -ge $fromUnix -and $_.ts -lt $toUnix })
    $prev = @($rows | Where-Object { $_.ts -ge $prevFromUnix -and $_.ts -lt $prevToUnix })
    $curKeySet = New-Object 'System.Collections.Generic.HashSet[string]'
    $curByTag = @{}
    $curSetByTag = @{}
    foreach ($r in $cur) {
        [void]$curKeySet.Add($r.key)
        if (-not $curByTag.ContainsKey($r.tag)) {
            $curByTag[$r.tag] = New-Object System.Collections.ArrayList
            $curSetByTag[$r.tag] = New-Object 'System.Collections.Generic.HashSet[string]'
        }
        [void]$curByTag[$r.tag].Add($r)
        [void]$curSetByTag[$r.tag].Add($r.key)
    }
    $prevSetByTag = @{}
    $prevKeySet = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($r in $prev) {
        [void]$prevKeySet.Add($r.key)
        if (-not $prevSetByTag.ContainsKey($r.tag)) { $prevSetByTag[$r.tag] = New-Object 'System.Collections.Generic.HashSet[string]' }
        [void]$prevSetByTag[$r.tag].Add($r.key)
    }
    $afterDedup = $curKeySet.Count

    # videos that appear under more than one tag in the current window.
    # share = partition membership / global afterDedup, so when this is
    # non-zero the per-partition shares overlap and do not sum to 1.
    $multiTagVideos = 0
    $keyTagCount = New-Object 'System.Collections.Generic.Dictionary[string,int]'
    foreach ($tk in @($curByTag.Keys)) {
        foreach ($vkey in $curSetByTag[$tk]) {
            if ($keyTagCount.ContainsKey($vkey)) { $keyTagCount[$vkey] = $keyTagCount[$vkey] + 1 }
            else { $keyTagCount[$vkey] = 1 }
        }
    }
    foreach ($cnt in $keyTagCount.Values) { if ($cnt -gt 1) { $multiTagVideos++ } }

    # --- aggregates ---------------------------------------------------------
    $items = New-Object System.Collections.ArrayList
    $untaggedRows = 0
    $completionMissing = 0
    $derivedCompletionRows = 0
    foreach ($r in $cur) {
        if ($r.tag -eq '<empty>') { $untaggedRows++ }
        if ($null -eq $r.completion) { $completionMissing++ }
        if ($r.compDerived) { $derivedCompletionRows++ }
    }
    $untaggedVideos = 0
    if ($curSetByTag.ContainsKey('<empty>')) { $untaggedVideos = $curSetByTag['<empty>'].Count }

    # union of tags seen in the current and the previous equal-length window:
    # a partition with videos only in the previous window is reported as
    # trend=dropped instead of silently disappearing.
    $allTags = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($t in @($curByTag.Keys)) { [void]$allTags.Add([string]$t) }
    foreach ($t in @($prevSetByTag.Keys)) { [void]$allTags.Add([string]$t) }
    $droppedPartitions = 0
    $droppedPrevVideos = 0
    foreach ($tag in @($allTags | Sort-Object)) {
        $g = @()
        if ($curByTag.ContainsKey($tag)) { $g = $curByTag[$tag] }
        $videos = 0
        if ($curSetByTag.ContainsKey($tag)) { $videos = $curSetByTag[$tag].Count }
        $prevVideos = 0
        if ($prevSetByTag.ContainsKey($tag)) { $prevVideos = $prevSetByTag[$tag].Count }
        if ($prevVideos -eq 0 -and $videos -gt 0) { $trend = 'new' }
        elseif ($videos -eq 0 -and $prevVideos -gt 0) { $trend = 'dropped' }
        elseif ($videos -gt $prevVideos) { $trend = 'up' }
        elseif ($videos -lt $prevVideos) { $trend = 'down' }
        else { $trend = 'flat' }
        if ($trend -eq 'dropped') { $droppedPartitions++; $droppedPrevVideos += $prevVideos }
        $deltaPct = $null
        if ($prevVideos -gt 0) { $deltaPct = [math]::Round((($videos - $prevVideos) / [double]$prevVideos) * 100.0, 1) }

        # latest row per distinct video + how many rows mention it.
        # Ordinal dictionaries: video keys are case-sensitive (BVabc != BVABC),
        # unlike PowerShell's case-insensitive hashtables.
        $vidLatest = New-Object 'System.Collections.Generic.Dictionary[string,object]'
        $vidCount = New-Object 'System.Collections.Generic.Dictionary[string,int]'
        $srcSet = New-Object 'System.Collections.Generic.HashSet[string]'
        $compSum = 0.0; $compN = 0; $derivedN = 0
        foreach ($r in $g) {
            [void]$srcSet.Add($r.src)
            if ($null -ne $r.completion) {
                $compSum += $r.completion; $compN++
                if ($r.compDerived) { $derivedN++ }
            }
            if (-not $vidLatest.ContainsKey($r.key)) {
                $vidLatest[$r.key] = $r; $vidCount[$r.key] = 1
            } else {
                $vidCount[$r.key] = $vidCount[$r.key] + 1
                if ($r.ts -ge $vidLatest[$r.key].ts) { $vidLatest[$r.key] = $r }
            }
        }
        $avgComp = $null
        if ($compN -gt 0) { $avgComp = [math]::Round($compSum / $compN, 4) }

        # keywords: terms that appear in the titles of distinct videos
        $termCount = @{}
        foreach ($k in @($vidLatest.Keys)) {
            $terms = Get-TitleTerms $vidLatest[$k].title
            foreach ($t in $terms) {
                if ($termCount.ContainsKey($t)) { $termCount[$t] = $termCount[$t] + 1 } else { $termCount[$t] = 1 }
            }
        }
        $kw = New-Object System.Collections.ArrayList
        $termList = @($termCount.GetEnumerator() | Where-Object {
            if ($tag -eq '<empty>') { return $true }
            if ($_.Key.Length -lt 2) { return $false }
            return (-not ($tag.Contains($_.Key) -or $_.Key.Contains($tag)))
        } | Sort-Object @{Expression = { -($_.Value * ($_.Key.Length - 1)) }}, @{Expression = { $_.Value }; Descending = $true }, @{Expression = { $_.Key }; Descending = $false })
        $picked = New-Object System.Collections.ArrayList
        foreach ($e in $termList) {
            if ($picked.Count -ge 5) { break }
            $t = [string]$e.Key
            $dup = $false
            foreach ($p in $picked) {
                $pt = [string]$p.Key
                if ($pt.Contains($t) -or $t.Contains($pt)) { $dup = $true; break }
                $minL = [math]::Min($pt.Length, $t.Length)
                for ($L = $minL; $L -ge 3; $L--) {
                    if ($pt.Contains($t.Substring(0, $L)) -or $pt.Contains($t.Substring($t.Length - $L, $L))) { $dup = $true; break }
                }
                if ($dup) { break }
            }
            if ($dup) { continue }
            [void]$picked.Add($e)
        }
        foreach ($e in $picked) {
            [void]$kw.Add([ordered]@{ term = $e.Key; videos = $e.Value })
        }

        # representative videos: most-seen rows first, then latest
        # (assignment inside @() emits nothing: keep the pipeline directly inside @())
        $sortedKeys = @($vidCount.Keys | Sort-Object @{Expression = { $vidCount[$_] }; Descending = $true }, @{Expression = { $vidLatest[$_].ts }; Descending = $true }, @{Expression = { $_ }; Descending = $false })
        # NOTE: local name must not be $Examples (case-insensitive clash with the [int] parameter).
        $exampleList = New-Object System.Collections.ArrayList
        foreach ($k in ($sortedKeys | Select-Object -First $Examples)) {
            $vr = $vidLatest[$k]
            $exUrl = ''
            if ($vr.bvid) { $exUrl = 'https://www.bilibili.com/video/' + [string]$vr.bvid }
            elseif ([long]$vr.aid -gt 0) { $exUrl = 'https://www.bilibili.com/video/av' + [string]$vr.aid }
            [void]$exampleList.Add([ordered]@{
                key = $vr.key; bvid = $vr.bvid; aid = $vr.aid; title = $vr.title; author = $vr.author
                viewAt = $vr.viewAt; duration = $vr.duration; completion = $vr.completion; views = $vidCount[$k]; url = $exUrl
            })
        }

        $share = 0.0
        if ($afterDedup -gt 0) { $share = [math]::Round($videos / [double]$afterDedup, 4) }

        $sourcesOut = @($srcSet | Sort-Object)
        [void]$items.Add([ordered]@{
            id = ('partition:' + $tag)
            kind = 'partition'
            tag = $tag
            isUntagged = ($tag -eq '<empty>')
            videos = $videos
            rawRows = $g.Count
            share = $share
            prevVideos = $prevVideos
            deltaVideos = ($videos - $prevVideos)
            deltaPct = $deltaPct
            trend = $trend
            avgCompletion = $avgComp
            completionRows = $compN
            keywords = @($kw)
            examples = @($exampleList)
            sources = @($sourcesOut)
        })
    }

    $sortedItems = @($items | Sort-Object @{Expression = { $_.videos }; Descending = $true }, @{Expression = { $_.tag }; Descending = $false })
    $topItems = @($sortedItems | Select-Object -First $Top)

    # month files expected inside the window but absent from the history dir
    $missingMonths = New-Object System.Collections.ArrayList
    $haveMonths = @{}
    foreach ($f in $files) { $haveMonths[$f.Name.Substring(0, 7)] = $true }
    $lastInclDto = $toDto.AddSeconds(-1)
    $curMonth = [DateTimeOffset]::new($fromDto.Year, $fromDto.Month, 1, 0, 0, 0, $script:Tz)
    $lastMonth = [DateTimeOffset]::new($lastInclDto.Year, $lastInclDto.Month, 1, 0, 0, 0, $script:Tz)
    while ($curMonth -le $lastMonth) {
        $mkey = $curMonth.ToString('yyyy-MM', $script:Inv)
        if (-not $haveMonths.ContainsKey($mkey)) { [void]$missingMonths.Add($mkey) }
        $curMonth = $curMonth.AddMonths(1)
    }

    $missing = @()
    if ($missingMonths.Count -gt 0) {
        $missing += [ordered]@{ field = 'history.months'; reason = 'no YYYY-MM.jsonl month file in the history directory for these expected months inside the window; their rows are not represented'; affected = $missingMonths.Count; months = @($missingMonths) }
    }
    if ($untaggedRows -gt 0) {
        $missing += [ordered]@{ field = 'tag'; reason = 'history rows with empty tag are grouped as <empty> (untagged); keywords still derive from titles'; affected = $untaggedRows }
    }
    if ($completionMissing -gt 0) {
        $missing += [ordered]@{ field = 'completion'; reason = 'completion is null and cannot be derived from progress/duration (progress>0, duration>0); avgCompletion covers numeric completion and derived rows only'; affected = $completionMissing }
    }
    $warnings = @(
        'Single-account viewing log: this represents one account exposure, not platform-wide public opinion.',
        'Topics are rule-based: partition (tag) is the topic unit; keywords are title n-grams (2-5 chars, plus ASCII words) among distinct videos in the window, not semantic clusters.',
        'share = partition videos / global afterDedup. A video viewed under several tags counts in each of those partitions, so shares overlap and do not sum to 1 by design; summary.multiTagVideos reports how many videos were seen under more than one tag.',
        'avgCompletion uses rows with numeric completion; when completion is null and progress>0 with duration>0 it is derived as min(1, progress/duration) (counted in summary.derivedCompletionRows); a 0.0 value can be real.',
        'Trend compares the equal-length window immediately before "from" (distinct videos per partition). Partitions with videos only in the previous window are reported with trend=dropped (videos=0, prevVideos>0); they appear in items only when Top reaches them.',
        'Representative videos are picked by row count then latest view; they are examples, not a ranking.',
        'Untagged rows (<empty>) often come from recommendation feeds; they are kept visible, not hidden.'
    )
    if ($multiTagVideos -gt 0) { $warnings += ('videos tagged in more than one partition this window: ' + $multiTagVideos + '; partition shares overlap and cannot be summed.') }
    if ($droppedPartitions -gt 0) { $warnings += ('partitions present only in the previous window (trend=dropped): ' + $droppedPartitions + ' carrying ' + $droppedPrevVideos + ' distinct videos; they are counted in distinctPartitions but only listed in items when Top reaches them.') }
    if ($badLines -gt 0) { $warnings += ('malformed/skipped json lines: ' + $badLines) }

    # top partition summary
    $topTag = $null; $topVideos = 0
    if ($sortedItems.Count -gt 0) { $topTag = $sortedItems[0].tag; $topVideos = $sortedItems[0].videos }

    $summary = [ordered]@{
        rawRows = $cur.Count
        afterDedup = $afterDedup
        distinctPartitions = $sortedItems.Count
        activePartitions = $curByTag.Count
        droppedPartitions = $droppedPartitions
        droppedPrevVideos = $droppedPrevVideos
        returned = $topItems.Count
        topTag = $topTag
        topVideos = $topVideos
        untaggedVideos = $untaggedVideos
        untaggedShare = $(if ($afterDedup -gt 0) { [math]::Round($untaggedVideos / [double]$afterDedup, 4) } else { 0.0 })
        multiTagVideos = $multiTagVideos
        completionCoverage = $(if ($cur.Count -gt 0) { [math]::Round(($cur.Count - $completionMissing) / [double]$cur.Count, 4) } else { 0.0 })
        derivedCompletionRows = $derivedCompletionRows
        prevRawRows = $prev.Count
        prevAfterDedup = $prevKeySet.Count
        historyTotalRows = $rows.Count
        missingMonths = $missingMonths.Count
    }

    $maxTsDto = ConvertFrom-UnixSeconds $maxTs
    $envelope = [ordered]@{
        schema = 'bili-preset/0.1'
        preset = 'weekly-topics'
        generatedAt = $generatedAt
        window = [ordered]@{
            from = (Format-Iso $fromDto); to = (Format-Iso $toDto); tz = 'Asia/Shanghai'; kind = $winKind
            toExclusive = $true
            previous = [ordered]@{ from = (Format-Iso $prevFromDto); to = (Format-Iso $prevToDto) }
        }
        dataAsOf = [ordered]@{ history = (Format-Iso $maxTsDto) }
        denominator = [ordered]@{
            unit = 'video-key'; rawRows = $cur.Count; afterDedup = $afterDedup
            keyRule = 'bvid; empty bvid falls back to aid:<aid> then row:<n>'; keyFallbackRows = $keyFallbackRows
            prevRawRows = $prev.Count; prevAfterDedup = $prevKeySet.Count
        }
        summary = $summary
        items = @($topItems)
        missing = @($missing)
        warnings = @($warnings)
        provenance = @($provenance)
    }
    return $envelope
}

# ============================================================================
#  P2  up-profile (local footprint only; zero new collection)
# ============================================================================
function Invoke-UpProfile {
    $upText = [string]$Up
    if ($null -eq $upText -or -not $upText.Trim()) { throw 'up-profile requires -Up <mid|BV|name>' }
    $upText = $upText.Trim()

    $followFull = Join-Path $DataRoot $FollowDir
    $dynFull = Join-Path $DataRoot $DynamicDir
    $watchUpFull = Join-Path $DataRoot $WatchUpDir
    $exportFull = Join-Path $DataRoot $ExportDir
    $favFull = Join-Path $DataRoot $FavDir
    $histFull = Join-Path $DataRoot $HistoryDir
    $masterPath = Join-Path $favFull $MasterFile
    $membersPath = Join-Path $followFull 'members.jsonl'
    $postsPath = Join-Path $watchUpFull 'updates.jsonl'

    $provenance = New-Object System.Collections.ArrayList
    $miss = New-Object System.Collections.ArrayList
    $warn = New-Object System.Collections.ArrayList
    $badLines = 0

    # --- follows (members.jsonl) -------------------------------------------
    $followRows = New-Object System.Collections.ArrayList
    $membersExists = Test-Path -LiteralPath $membersPath
    if ($membersExists) {
        [void]$provenance.Add(($FollowDir + '\members.jsonl'))
        foreach ($line in (Read-LinesShared $membersPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $o = $null
            try { $o = $line | ConvertFrom-Json } catch { $badLines++; continue }
            if ($null -eq $o) { $badLines++; continue }
            $midT = ConvertTo-IdText $o.mid
            if (-not $midT) { $badLines++; continue }
            $tagid = $null
            if ($null -ne $o.tagid) { try { $tagid = [long]$o.tagid } catch { $tagid = $null } }
            $ft = $null
            if ($null -ne $o.follow_time -and [string]$o.follow_time -ne '') { try { $ft = [long]$o.follow_time } catch { $ft = $null } }
            [void]$followRows.Add([pscustomobject]@{
                midText = $midT; uname = [string]$o.uname; tag = [string]$o.tag; tagid = $tagid; followUnix = $ft
            })
        }
    }
    else {
        [void]$miss.Add([ordered]@{ field = 'follows'; reason = 'members.jsonl not found in the follows directory; follow groups/special flag unavailable'; affected = 1 })
    }

    # --- watch history ------------------------------------------------------
    $histFiles = @()
    if (Test-Path -LiteralPath $histFull) {
        $histFiles = @(Get-ChildItem -LiteralPath $histFull -Filter '*.jsonl' -File | Where-Object { $_.Name -match '^\d{4}-\d{2}\.jsonl$' } | Sort-Object Name)
    }
    $watchRows = New-Object System.Collections.ArrayList
    $histMaxTs = [long]0
    $histSeq = 0
    foreach ($f in $histFiles) {
        [void]$provenance.Add(($HistoryDir + '\' + $f.Name))
        foreach ($line in (Read-LinesShared $f.FullName)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $o = $null
            try { $o = $line | ConvertFrom-Json } catch { $badLines++; continue }
            if ($null -eq $o) { $badLines++; continue }
            $histSeq++
            $ts = [long]0
            if ($null -ne $o.view_at) { try { $ts = [long]$o.view_at } catch { $badLines++; continue } }
            if ($ts -gt 100000000000) { $ts = [long][math]::Floor($ts / 1000.0) }
            if ($ts -lt 1 -or $ts -gt 4102444800) { $badLines++; continue }
            $key = [string]$o.bvid
            $keyFallback = $false
            if (-not $key) {
                if ($null -ne $o.aid -and [string]$o.aid -ne '') { $key = 'aid:' + (ConvertTo-IdText $o.aid) }
                else { $key = 'row:' + [string]$histSeq }
                $keyFallback = $true
            }
            $tag = [string]$o.tag
            if (-not $tag) { $tag = '<empty>' }
            $comp = $null; $compDerived = $false
            if ($null -ne $o.completion) { try { $comp = [double]$o.completion } catch { $comp = $null } }
            if ($null -eq $comp -and $null -ne $o.progress -and $null -ne $o.duration) {
                $pg = 0.0; $du = 0.0
                try { $pg = [double]$o.progress; $du = [double]$o.duration } catch { $pg = 0.0; $du = 0.0 }
                if ($du -gt 0 -and $pg -gt 0) {
                    $v = $pg / $du
                    if ($v -lt 0) { $v = 0.0 }
                    if ($v -gt 1) { $v = 1.0 }
                    $comp = [math]::Round($v, 4); $compDerived = $true
                }
            }
            if ($null -ne $comp) {
                if ($comp -lt 0) { $comp = 0.0 }
                if ($comp -gt 1) { $comp = 1.0 }
            }
            [void]$watchRows.Add([pscustomobject]@{
                ts = $ts; key = $key; keyFallback = $keyFallback; tag = $tag; author = [string]$o.author
                authorMidText = (ConvertTo-IdText $o.author_mid); bvid = [string]$o.bvid
                completion = $comp; compDerived = $compDerived
            })
            if ($ts -gt $histMaxTs) { $histMaxTs = $ts }
        }
    }

    # --- favorites master ---------------------------------------------------
    $masterRows = New-Object System.Collections.ArrayList
    $favMaxStatsDto = $null
    $masterExists = Test-Path -LiteralPath $masterPath
    if ($masterExists) {
        [void]$provenance.Add(($FavDir + '\' + $MasterFile))
        $ms = 0
        foreach ($line in (Read-LinesShared $masterPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $o = $null
            try { $o = $line | ConvertFrom-Json } catch { $badLines++; continue }
            if ($null -eq $o) { $badLines++; continue }
            $ms++
            $bvid = [string]$o.bvid
            $key = $bvid
            if (-not $key) {
                if ($null -ne $o.aid -and [string]$o.aid -ne '') { $key = 'aid:' + (ConvertTo-IdText $o.aid) }
                else { $key = 'row:' + [string]$ms }
            }
            $fl = New-Object System.Collections.ArrayList
            if ($o.folders) { foreach ($x in @($o.folders)) { $sx = [string]$x; if ($sx) { [void]$fl.Add($sx) } } }
            $pf = [string]$o.folder
            if ($fl.Count -eq 0) { if ($pf) { [void]$fl.Add($pf) } }
            elseif ($pf -and (-not $fl.Contains($pf))) { [void]$fl.Insert(0, $pf) }
            $inv = $false
            if ($o.invalid -is [bool]) { $inv = [bool]$o.invalid }
            elseif ([string]$o.invalid -match '^(?i:true|1)$') { $inv = $true }
            $favDto = $null
            if ($null -ne $o.fav_time) { try { $favDto = ConvertFrom-UnixSeconds ([long]$o.fav_time) } catch { $favDto = $null } }
            $statsDto = ConvertTo-Dto ([string]$o.stats_at)
            if ($null -ne $statsDto -and ($null -eq $favMaxStatsDto -or $statsDto -gt $favMaxStatsDto)) { $favMaxStatsDto = $statsDto }
            [void]$masterRows.Add([pscustomobject]@{
                key = $key; bvid = $bvid; upper = [string]$o.upper; upperMidText = (ConvertTo-IdText $o.upper_mid)
                invalid = $inv; favDto = $favDto; folders = @($fl)
            })
        }
    }

    # --- dynamics archive (sparse; DynamicDir\YYYY-MM-DD.jsonl) --------------
    $dynRows = New-Object System.Collections.ArrayList
    $dynMaxTs = [long]0
    $dynFiles = @()
    if (Test-Path -LiteralPath $dynFull) { $dynFiles = @(Get-ChildItem -LiteralPath $dynFull -Filter '*.jsonl' -File | Sort-Object Name) }
    foreach ($f in $dynFiles) {
        [void]$provenance.Add(($DynamicDir + '\' + $f.Name))
        foreach ($line in (Read-LinesShared $f.FullName)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $o = $null
            try { $o = $line | ConvertFrom-Json } catch { $badLines++; continue }
            if ($null -eq $o) { $badLines++; continue }
            $ts = [long]0
            if ($null -ne $o.ts) { try { $ts = [long]$o.ts } catch { $ts = [long]0 } }
            if ($ts -gt 100000000000) { $ts = [long][math]::Floor($ts / 1000.0) }
            if ($ts -lt 0 -or $ts -gt 4102444800) { $ts = [long]0 }
            if ($ts -le 0) {
                $d = ConvertTo-Dto ([string]$o.pub_time)
                if ($null -ne $d) { $ts = $d.ToUnixTimeSeconds() }
            }
            if ($ts -le 0 -or $ts -gt 4102444800) { $badLines++; continue }
            $dto = [DateTimeOffset]::FromUnixTimeSeconds($ts).ToOffset($script:Tz)
            [void]$dynRows.Add([pscustomobject]@{
                midText = (ConvertTo-IdText $o.mid); ts = $ts; tsIso = (Format-Iso $dto); id = [string]$o.id
                type = [string]$o.type; title = [string]$o.title; url = [string]$o.url
            })
            if ($ts -gt $dynMaxTs) { $dynMaxTs = $ts }
        }
    }

    # --- WatchUps uploads (WatchUpDir\updates.jsonl) -------------------------
    $postRows = New-Object System.Collections.ArrayList
    $postMaxTimeIso = $null
    $postMaxTimeUnix = [long]0
    $postsExists = Test-Path -LiteralPath $postsPath
    if ($postsExists) {
        [void]$provenance.Add(($WatchUpDir + '\updates.jsonl'))
        foreach ($line in (Read-LinesShared $postsPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $o = $null
            try { $o = $line | ConvertFrom-Json } catch { $badLines++; continue }
            if ($null -eq $o) { $badLines++; continue }
            $ct = $null
            if ($null -ne $o.created) { try { $ct = ConvertFrom-UnixSeconds ([long]$o.created) } catch { $ct = $null } }
            if ($null -ne $ct) { if ($ct.ToUnixTimeSeconds() -gt 4102444800) { $ct = $null } }
            $tt = [long]0
            if ($null -ne $o.time) { try { $tt = [long]$o.time } catch { $tt = [long]0 } }
            if ($tt -gt 100000000000) { $tt = [long][math]::Floor($tt / 1000.0) }
            if ($tt -lt 0 -or $tt -gt 4102444800) { $tt = [long]0 }
            if ($tt -gt $postMaxTimeUnix) { $postMaxTimeUnix = $tt }
            $cts = [long]0
            if ($null -ne $ct) { $cts = $ct.ToUnixTimeSeconds() }
            [void]$postRows.Add([pscustomobject]@{
                midText = (ConvertTo-IdText $o.mid); up = [string]$o.up; bvid = [string]$o.bvid; title = [string]$o.title
                createdDto = $ct; createdTs = $cts; play = $o.play; url = [string]$o.url
            })
        }
        if ($postMaxTimeUnix -gt 0 -and $postMaxTimeUnix -le 4102444800) { $postMaxTimeIso = Format-Iso ([DateTimeOffset]::FromUnixTimeSeconds($postMaxTimeUnix).ToOffset($script:Tz)) }
    }

    # --- article archives (any manifest.json with up.mid under ExportDir) ----
    $articleManifests = New-Object System.Collections.ArrayList
    if (Test-Path -LiteralPath $exportFull) {
        foreach ($mf in @(Get-ChildItem -LiteralPath $exportFull -Filter 'manifest.json' -Recurse -File -ErrorAction SilentlyContinue | Sort-Object FullName)) {
            $j = $null
            try { $j = [System.IO.File]::ReadAllText($mf.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { continue }
            if ($null -eq $j -or $null -eq $j.up -or $null -eq $j.up.mid) { continue }
            $arts = New-Object System.Collections.ArrayList
            foreach ($a in @($j.articles)) {
                if ($null -eq $a) { continue }
                $pd = $null
                if ($null -ne $a.publish_time) { try { $pd = ConvertFrom-UnixSeconds ([long]$a.publish_time) } catch { $pd = $null } }
                [void]$arts.Add([pscustomobject]@{ id = [string]$a.id; title = [string]$a.title; publishDto = $pd; words = $a.words; file = [string]$a.file })
            }
            [void]$articleManifests.Add([pscustomobject]@{
                midText = (ConvertTo-IdText $j.up.mid); upName = [string]$j.up.name; listed = $j.listed; total = $j.total
                saved = $j.saved; failed = $j.failed; generated = [string]$j.generated; generatedDto = (ConvertTo-Dto ([string]$j.generated)); articles = @($arts)
            })
            $sub = $mf.FullName.Substring($exportFull.Length).TrimStart('\')
            [void]$provenance.Add(($ExportDir + '\' + $sub))
        }
    }

    # --- WatchUps membership (config) ---------------------------------------
    $watchUpSet = $null
    if ($Cfg -and $Cfg.WatchUps) {
        $watchUpSet = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($w in @($Cfg.WatchUps)) {
            if ($null -eq $w) { continue }
            $wm = ConvertTo-IdText $w.mid
            if ($wm) { [void]$watchUpSet.Add($wm) }
        }
    }

    # --- resolve UP input: mid / BV / name ----------------------------------
    $midText = ''
    $resolvedBy = ''
    $lookupBvid = ''
    $bvidOwnerSource = ''
    $cmpIC = [System.StringComparison]::OrdinalIgnoreCase
    if ($upText -match '^\d+$') {
        $midText = $upText; $resolvedBy = 'mid'
        if ($midText.Length -gt 1) { try { $midText = ([long]$midText).ToString([System.Globalization.CultureInfo]::InvariantCulture) } catch { } }
    }
    elseif ($upText -match '^BV[0-9A-Za-z]{10}$') {
        $lookupBvid = $upText
        foreach ($r in $watchRows) {
            if ($r.bvid -and $r.authorMidText -and [string]::Equals($r.bvid, $lookupBvid, $cmpIC)) { $midText = $r.authorMidText; $bvidOwnerSource = 'watch'; break }
        }
        if (-not $midText) {
            foreach ($r in $masterRows) {
                if ($r.bvid -and $r.upperMidText -and [string]::Equals($r.bvid, $lookupBvid, $cmpIC)) { $midText = $r.upperMidText; $bvidOwnerSource = 'favorites'; break }
            }
        }
        if (-not $midText) {
            foreach ($r in $postRows) {
                if ($r.bvid -and $r.midText -and [string]::Equals($r.bvid, $lookupBvid, $cmpIC)) { $midText = $r.midText; $bvidOwnerSource = 'posts'; break }
            }
        }
        if (-not $midText) { throw ('BV not found in local archive (watch/favorites/updates): ' + $lookupBvid) }
        $resolvedBy = 'bvid'
    }
    else {
        $cand = New-Object 'System.Collections.Generic.Dictionary[string,string]'
        foreach ($r in $followRows) { if ($r.uname -and $r.midText -and (-not $cand.ContainsKey($r.midText))) { $cand[$r.midText] = $r.uname } }
        foreach ($r in $watchRows) { if ($r.author -and $r.authorMidText -and (-not $cand.ContainsKey($r.authorMidText))) { $cand[$r.authorMidText] = $r.author } }
        foreach ($r in $masterRows) { if ($r.upper -and $r.upperMidText -and (-not $cand.ContainsKey($r.upperMidText))) { $cand[$r.upperMidText] = $r.upper } }
        foreach ($r in $postRows) { if ($r.up -and $r.midText -and (-not $cand.ContainsKey($r.midText))) { $cand[$r.midText] = $r.up } }
        foreach ($r in $articleManifests) { if ($r.upName -and $r.midText -and (-not $cand.ContainsKey($r.midText))) { $cand[$r.midText] = $r.upName } }
        $exact = New-Object System.Collections.ArrayList
        foreach ($kv in $cand.GetEnumerator()) { if ([string]::Equals($kv.Value, $upText, $cmpIC)) { [void]$exact.Add($kv.Key) } }
        $hits = @()
        if ($exact.Count -ge 1) { $hits = @($exact) }
        else {
            $partial = New-Object System.Collections.ArrayList
            foreach ($kv in $cand.GetEnumerator()) { if ($kv.Value.IndexOf($upText, $cmpIC) -ge 0) { [void]$partial.Add($kv.Key) } }
            $hits = @($partial)
        }
        if ($hits.Count -eq 0) { throw ('no UP matched -Up: ' + $upText + ' (searched follows, watch history, favorites, watch-ups updates, article archives)') }
        if ($hits.Count -gt 1) {
            $names = @()
            foreach ($h in @($hits | Select-Object -First 8)) { $names += ($h + ':' + $cand[$h]) }
            throw ('-Up name is ambiguous (' + $hits.Count + ' matches): ' + ($names -join '; ') + '. Pass a mid, a BV or a longer name.')
        }
        $midText = [string]$hits[0]
        $resolvedBy = 'name'
    }

    # display name: follows first, then favorites, history, updates, articles
    $displayName = ''
    foreach ($r in $followRows) { if ($r.midText -eq $midText -and $r.uname) { $displayName = $r.uname; break } }
    if (-not $displayName) { foreach ($r in $masterRows) { if ($r.upperMidText -eq $midText -and $r.upper) { $displayName = $r.upper; break } } }
    if (-not $displayName) { foreach ($r in $watchRows) { if ($r.authorMidText -eq $midText -and $r.author) { $displayName = $r.author; break } } }
    if (-not $displayName) { foreach ($r in $postRows) { if ($r.midText -eq $midText -and $r.up) { $displayName = $r.up; break } } }
    if (-not $displayName) { foreach ($r in $articleManifests) { if ($r.midText -eq $midText -and $r.upName) { $displayName = $r.upName; break } } }
    if (-not $displayName) { $displayName = $upText }

    # --- follow info ---------------------------------------------------------
    # Special group: tagid -10 in Bilibili members data, or the group name
    # (the group name is built from code points to keep this file pure ASCII).
    $specialTagName = -join @([char]0x7279, [char]0x522B, [char]0x5173, [char]0x6CE8)
    $tFollowRows = @($followRows | Where-Object { $_.midText -eq $midText })
    $followed = $null
    $isSpecial = $null
    $groups = $null
    $followBlock = $null
    $followUnix = $null
    if ($membersExists) {
        $followed = ($tFollowRows.Count -gt 0)
        $isSpecial = $false
        $groups = New-Object System.Collections.ArrayList
        $groupSeen = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($r in $tFollowRows) {
            if (($null -ne $r.tagid -and [long]$r.tagid -eq -10) -or [string]::Equals($r.tag, $specialTagName, [System.StringComparison]::Ordinal)) { $isSpecial = $true }
            $gkey = ([string]$r.tagid + '|' + [string]$r.tag)
            if (-not $groupSeen.Contains($gkey)) {
                [void]$groupSeen.Add($gkey)
                [void]$groups.Add([ordered]@{ tagid = $r.tagid; tag = $r.tag })
            }
            if ($null -ne $r.followUnix -and $r.followUnix -gt 0 -and $r.followUnix -le 4102444800) { if ($null -eq $followUnix -or $r.followUnix -lt $followUnix) { $followUnix = $r.followUnix } }
        }
        if ($followed) {
            $ftDto = $null
            if ($null -ne $followUnix) { $ftDto = ConvertFrom-UnixSeconds $followUnix }
            $followBlock = [ordered]@{
                followTime = (Format-Iso $ftDto)
                daysSinceFollow = (Get-DaysSince $nowDto $ftDto)
                note = 'follow_time is the recorded follow time (background only); it is not recent activity'
            }
            if ($null -eq $ftDto) {
                [void]$miss.Add([ordered]@{ field = 'follow.followTime'; reason = 'follow row has no usable follow_time'; affected = $tFollowRows.Count })
            }
        }
        else {
            [void]$miss.Add([ordered]@{ field = 'follow'; reason = 'UP is not in local follows archive (members.jsonl)'; affected = 1 })
        }
    }
    # When members.jsonl is missing, followed/isSpecial/groups/follow stay $null
    # and only the follows entry in missing explains why.

    # --- watch footprint -----------------------------------------------------
    $watchBlock = $null
    if ($histFiles.Count -gt 0) {
        $wKeys = New-Object 'System.Collections.Generic.HashSet[string]'
        $tagSets = New-Object 'System.Collections.Generic.Dictionary[string,object]'
        $tagOrder = New-Object System.Collections.ArrayList
        $keyTags = New-Object 'System.Collections.Generic.Dictionary[string,object]'
        $wRows = 0; $firstTs = [long]0; $lastTs = [long]0
        $sumComp = 0.0; $compN = 0; $derivedN = 0; $compMissing = 0; $fbRows = 0
        foreach ($r in $watchRows) {
            if ($r.authorMidText -ne $midText) { continue }
            $wRows++
            [void]$wKeys.Add($r.key)
            if ($r.keyFallback) { $fbRows++ }
            if ($r.ts -gt 0) {
                if ($firstTs -eq 0 -or $r.ts -lt $firstTs) { $firstTs = $r.ts }
                if ($r.ts -gt $lastTs) { $lastTs = $r.ts }
            }
            if ($null -ne $r.completion) {
                $sumComp += [double]$r.completion; $compN++
                if ($r.compDerived) { $derivedN++ }
            }
            else { $compMissing++ }
            if (-not $tagSets.ContainsKey($r.tag)) {
                $tagSets[$r.tag] = (New-Object 'System.Collections.Generic.HashSet[string]')
                [void]$tagOrder.Add($r.tag)
            }
            $tSet = $tagSets[$r.tag]
            [void]$tSet.Add($r.key)
            if (-not $keyTags.ContainsKey($r.key)) { $keyTags[$r.key] = (New-Object 'System.Collections.Generic.HashSet[string]') }
            $kT = $keyTags[$r.key]
            [void]$kT.Add($r.tag)
        }
        $wVideos = $wKeys.Count
        $firstIso = $null; $lastIso = $null; $daysSinceLast = $null
        if ($firstTs -gt 0) { $firstIso = Format-Iso ([DateTimeOffset]::FromUnixTimeSeconds($firstTs).ToOffset($script:Tz)) }
        if ($lastTs -gt 0) {
            $lastDto = [DateTimeOffset]::FromUnixTimeSeconds($lastTs).ToOffset($script:Tz)
            $lastIso = Format-Iso $lastDto
            $daysSinceLast = Get-DaysSince $nowDto $lastDto
        }
        $avgComp = $null
        if ($compN -gt 0) { $avgComp = [math]::Round($sumComp / [double]$compN, 4) }
        else { [void]$miss.Add([ordered]@{ field = 'watch.avgCompletion'; reason = 'no computable completion rows for this UP (completion null and progress/duration not derivable)'; affected = $wRows }) }

        $tagItems = New-Object System.Collections.ArrayList
        foreach ($tg in $tagOrder) {
            $cnt = $tagSets[$tg].Count
            $share = 0.0
            if ($wVideos -gt 0) { $share = [math]::Round($cnt / [double]$wVideos, 4) }
            [void]$tagItems.Add([pscustomobject]@{ tag = $tg; videos = $cnt; share = $share })
        }
        $tagSorted = @($tagItems | Sort-Object @{ Expression = { $_.videos }; Descending = $true }, @{ Expression = { $_.tag }; Descending = $false })
        $topTagList = @()
        for ($i = 0; $i -lt [math]::Min($Top, $tagSorted.Count); $i++) {
            $t = $tagSorted[$i]
            $topTagList += [ordered]@{ tag = $t.tag; videos = $t.videos; share = $t.share }
        }
        $multiTag = 0
        foreach ($kv in $keyTags.GetEnumerator()) { if ($kv.Value.Count -gt 1) { $multiTag++ } }
        $untagged = 0
        if ($tagSets.ContainsKey('<empty>')) { $untagged = $tagSets['<empty>'].Count }
        $watchBlock = [ordered]@{
            rows = $wRows; videos = $wVideos; keyFallbackRows = $fbRows
            firstViewAt = $firstIso; lastViewAt = $lastIso; daysSinceLastView = $daysSinceLast
            avgCompletion = $avgComp; completionRows = $compN; derivedCompletionRows = $derivedN; completionMissingRows = $compMissing
            partitionsTotal = $tagOrder.Count; multiTagVideos = $multiTag; untaggedVideos = $untagged
            partitions = @($topTagList)
        }
        if ($multiTag -gt 0) { [void]$warn.Add('Tag shares overlap: videos seen under more than one tag: ' + $multiTag + '; shares cannot be summed.') }
        if ($fbRows -gt 0) { [void]$warn.Add('Watch rows without bvid (article/live/PGC or missing id): ' + $fbRows + '; they fall back to aid:<aid> or row:<n> keys.') }
    }
    else {
        [void]$miss.Add([ordered]@{ field = 'watch'; reason = 'no history month files (YYYY-MM.jsonl) under the history directory'; affected = 1 })
    }

    # --- favorites footprint ---------------------------------------------------
    $favBlock = $null
    if ($masterExists) {
        $fKeys = New-Object 'System.Collections.Generic.HashSet[string]'
        $fRows = 0; $fInvalid = 0; $fLastFavDto = $null
        $fFolderSet = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($r in $masterRows) {
            if ($r.upperMidText -ne $midText) { continue }
            $fRows++
            [void]$fKeys.Add($r.key)
            if ($r.invalid) { $fInvalid++ }
            if ($null -ne $r.favDto -and ($null -eq $fLastFavDto -or $r.favDto -gt $fLastFavDto)) { $fLastFavDto = $r.favDto }
            foreach ($fo in @($r.folders)) { if ($fo) { [void]$fFolderSet.Add([string]$fo) } }
        }
        $favBlock = [ordered]@{
            rows = $fRows; videos = $fKeys.Count; invalid = $fInvalid
            lastFavAt = (Format-Iso $fLastFavDto); daysSinceLastFav = (Get-DaysSince $nowDto $fLastFavDto)
            foldersTotal = $fFolderSet.Count
        }
        if ($fRows -gt $fKeys.Count) {
            [void]$warn.Add('Favorites footprint: rows exceed distinct videos (duplicate rows for one or more video keys); rows and invalid are row-level counts, videos is distinct keys.')
        }
        if ($null -eq $fLastFavDto -and $fRows -gt 0) {
            [void]$miss.Add([ordered]@{ field = 'favorites.lastFavAt'; reason = 'favorited rows exist but no usable fav_time'; affected = $fRows })
        }
    }
    else {
        [void]$miss.Add([ordered]@{ field = 'favorites'; reason = 'favorites master file not found; favorites footprint unavailable'; affected = 1 })
    }

    # --- dynamics (sparse local archive) ---------------------------------------
    $dynTarget = @($dynRows | Where-Object { $_.midText -eq $midText })
    $dynBlock = $null
    if ($dynTarget.Count -gt 0) {
        $dSorted = @($dynTarget | Sort-Object @{ Expression = { $_.ts }; Descending = $true }, @{ Expression = { $_.id }; Descending = $false })
        $dlatest = @()
        for ($i = 0; $i -lt [math]::Min($Examples, $dSorted.Count); $i++) {
            $d = $dSorted[$i]
            $dlatest += [ordered]@{ id = $d.id; type = $d.type; title = $d.title; publishedAt = $d.tsIso; url = $d.url }
        }
        $lastD = $dSorted[0]
        $dynBlock = [ordered]@{
            observed = $true; count = $dSorted.Count; lastDynamicAt = $lastD.tsIso; lastDynamicTitle = $lastD.title
            daysSinceLastDynamic = (Get-DaysSince $nowDto ([DateTimeOffset]::FromUnixTimeSeconds($lastD.ts).ToOffset($script:Tz)))
            latest = @($dlatest)
        }
    }
    else {
        $dynBlock = [ordered]@{
            observed = $false; count = $null; lastDynamicAt = $null; lastDynamicTitle = $null; daysSinceLastDynamic = $null; latest = @()
            reason = 'no rows for this UP in the local dynamics archive (sparse collection; unobserved is not the same as no posts)'
        }
        [void]$miss.Add([ordered]@{ field = 'dynamics'; reason = 'no local dynamics rows for this UP: unobserved, not proof of inactivity'; affected = 1 })
    }

    # --- uploads tracked by WatchUps --------------------------------------------
    $postTarget = @($postRows | Where-Object { $_.midText -eq $midText })
    $tracked = $false
    if ($null -ne $watchUpSet) { $tracked = $watchUpSet.Contains($midText) } else { $tracked = ($postTarget.Count -gt 0) }
    $postBlock = $null
    if ($tracked -and -not $postsExists) {
        $postBlock = [ordered]@{
            tracked = $true; count = $null; lastPostAt = $null; latest = @()
            reason = 'UP is tracked in config.WatchUps but updates.jsonl is missing from the WatchUps directory; upload data unavailable'
        }
        [void]$miss.Add([ordered]@{ field = 'posts'; reason = 'tracked UP but updates.jsonl not found in the WatchUps directory; upload data unavailable'; affected = 1 })
    }
    elseif ($tracked) {
        $pSorted = @($postTarget | Sort-Object @{ Expression = { $_.createdTs }; Descending = $true }, @{ Expression = { $_.bvid }; Descending = $false })
        $platest = @()
        for ($i = 0; $i -lt [math]::Min($Examples, $pSorted.Count); $i++) {
            $p = $pSorted[$i]
            $platest += [ordered]@{ bvid = $p.bvid; title = $p.title; createdAt = (Format-Iso $p.createdDto); play = $p.play; url = $p.url }
        }
        $lastPostIso = $null
        if ($pSorted.Count -gt 0 -and $null -ne $pSorted[0].createdDto) { $lastPostIso = Format-Iso $pSorted[0].createdDto }
        $postBlock = [ordered]@{
            tracked = $true; count = $pSorted.Count; lastPostAt = $lastPostIso; latest = @($platest)
            note = 'video uploads only; coverage is limited to WatchUps entries in config.json, not a full upload history'
        }
    }
    else {
        $postBlock = [ordered]@{
            tracked = $false; count = $null; lastPostAt = $null; latest = @()
            reason = 'UP is not in config.WatchUps; recent uploads are not collected'
        }
        [void]$miss.Add([ordered]@{ field = 'posts'; reason = 'UP is not in config.WatchUps; recent uploads are not collected'; affected = 1 })
    }

    # --- article archive ---------------------------------------------------------
    $artTarget = @($articleManifests | Where-Object { $_.midText -eq $midText })
    $artBlock = $null
    if ($artTarget.Count -gt 0) {
        $artSorted = @($artTarget | Sort-Object @{ Expression = { if ($null -ne $_.generatedDto) { $_.generatedDto.Ticks } else { [long]0 } }; Descending = $true }, @{ Expression = { $_.generated }; Descending = $true })
        $am = $artSorted[0]
        $aSorted = @($am.articles | Sort-Object @{ Expression = { $_.publishDto }; Descending = $true }, @{ Expression = { $_.id }; Descending = $false })
        $alatest = @()
        for ($i = 0; $i -lt [math]::Min($Examples, $aSorted.Count); $i++) {
            $a = $aSorted[$i]
            $alatest += [ordered]@{ cvId = $a.id; title = $a.title; publishedAt = (Format-Iso $a.publishDto); words = $a.words; file = $a.file }
        }
        $artBlock = [ordered]@{
            archived = $true; upName = $am.upName; listed = $am.listed; total = $am.total; saved = $am.saved; failed = $am.failed
            generatedAt = $am.generated; latest = @($alatest)
        }
    }
    else {
        $artBlock = [ordered]@{
            archived = $false; listed = $null; total = $null; saved = $null; failed = $null; latest = @()
            reason = 'no archive-articles manifest for this UP under the export directory'
        }
        [void]$miss.Add([ordered]@{ field = 'articles'; reason = 'no archive-articles manifest for this UP under the export directory'; affected = 1 })
    }

    # --- assemble ---------------------------------------------------------------
    $midOut = $midText
    try { $midOut = [long]$midText } catch { $midOut = $midText }

    $grpNames = $null
    if ($null -ne $groups) {
        $grpNames = @()
        foreach ($g in @($groups)) { if ($g.tag) { $grpNames += [string]$g.tag } }
    }

    $item = [ordered]@{
        id = $midText
        mid = $midOut
        name = $displayName
        followed = $followed
        isSpecial = $isSpecial
        groups = $(if ($null -eq $groups) { $null } else { @($groups) })
        follow = $followBlock
        watch = $watchBlock
        favorites = $favBlock
        dynamics = $dynBlock
        posts = $postBlock
        articles = $artBlock
    }

    $denRaw = 0; $denDedup = 0; $denFb = 0
    if ($null -ne $watchBlock) { $denRaw = [int]$watchBlock.rows; $denDedup = [int]$watchBlock.videos; $denFb = [int]$watchBlock.keyFallbackRows }
    $sWatchRows = $null; $sWatchVideos = $null; $sAvg = $null; $sPart = $null; $sDynObs = $false; $sDynCount = $null; $sPostTracked = $false; $sPostCount = $null; $sArtSaved = $null
    if ($null -ne $watchBlock) { $sWatchRows = [int]$watchBlock.rows; $sWatchVideos = [int]$watchBlock.videos; $sAvg = $watchBlock.avgCompletion; $sPart = [int]$watchBlock.partitionsTotal }
    if ($null -ne $favBlock) { $sFavRows = [int]$favBlock.rows; $sFavVideos = [int]$favBlock.videos } else { $sFavRows = $null; $sFavVideos = $null }
    if ($null -ne $dynBlock) { $sDynObs = [bool]$dynBlock.observed; $sDynCount = $dynBlock.count }
    if ($null -ne $postBlock) { $sPostTracked = [bool]$postBlock.tracked; $sPostCount = $postBlock.count }
    if ($null -ne $artBlock -and $artBlock.archived) { $sArtSaved = $artBlock.saved }

    $summary = [ordered]@{
        mid = $midOut; name = $displayName; followed = $followed; isSpecial = $isSpecial; groups = $grpNames
        watchRows = $sWatchRows; watchVideos = $sWatchVideos; avgCompletion = $sAvg; partitionsTotal = $sPart
        favRows = $sFavRows; favVideos = $sFavVideos
        dynamicsObserved = $sDynObs; dynamicsCount = $sDynCount
        postsTracked = $sPostTracked; postsCount = $sPostCount
        articlesSaved = $sArtSaved
    }

    $dataAsOf = [ordered]@{}
    if ($histMaxTs -gt 0) { $dataAsOf['history'] = (Format-Iso ([DateTimeOffset]::FromUnixTimeSeconds($histMaxTs).ToOffset($script:Tz))) }
    if ($null -ne $favMaxStatsDto) { $dataAsOf['fav'] = (Format-Iso $favMaxStatsDto) }
    if ($membersExists) { $dataAsOf['follows'] = (Format-Iso ([DateTimeOffset](Get-Item -LiteralPath $membersPath).LastWriteTime.ToUniversalTime()).ToOffset($script:Tz)) }
    if ($dynMaxTs -gt 0) { $dataAsOf['dynamics'] = (Format-Iso ([DateTimeOffset]::FromUnixTimeSeconds($dynMaxTs).ToOffset($script:Tz))) }
    if ($null -ne $postMaxTimeIso) { $dataAsOf['posts'] = $postMaxTimeIso }

    [void]$warn.Add('Local single-account footprint only: counts reflect what this archive recorded, not the platform-wide history of this UP.')
    [void]$warn.Add('Watch counts come from history month files present locally (archive coverage begins 2026-08); missing months are not counted.')
    [void]$warn.Add('follow_time is the recorded follow time; it is background, not recent activity.')
    [void]$warn.Add('Favorites are a snapshot of currently favorited videos; removed favorites are absent, and invalid=true rows are no longer available.')
    [void]$warn.Add('The dynamics archive is sparse (only collected dates); no local rows means unobserved, not proof of inactivity.')
    [void]$warn.Add('Uploads (posts) only cover UPs listed in config.WatchUps; it is not a full upload history.')
    [void]$warn.Add('avgCompletion is computed over rows with numeric completion or derivable progress/duration only (completionRows / derivedCompletionRows).')
    [void]$warn.Add('Tag shares use distinct videos of this UP as denominator; a video seen under several tags counts in each, so shares overlap.')
    if ($badLines -gt 0) { [void]$warn.Add('malformed/skipped json lines: ' + $badLines) }
    if ($null -eq $watchUpSet) { [void]$warn.Add('config.WatchUps is unavailable; posts.tracked falls back to the presence of updates rows for this UP.') }

    $queryBlock = [ordered]@{ up = $upText; resolvedBy = $resolvedBy; mid = $midText }
    if ($lookupBvid) { $queryBlock['bvid'] = $lookupBvid; $queryBlock['bvidOwnerSource'] = $bvidOwnerSource }

    $envelope = [ordered]@{
        schema = 'bili-preset/0.1'
        preset = 'up-profile'
        generatedAt = $generatedAt
        window = $null
        query = $queryBlock
        dataAsOf = $dataAsOf
        denominator = [ordered]@{
            unit = 'video-key'; keyRule = 'bvid; empty bvid falls back to aid:<aid> then row:<n>'
            rawRows = $denRaw; afterDedup = $denDedup; keyFallbackRows = $denFb
            scope = 'watch rows of the profiled UP in the local history archive'
        }
        summary = $summary
        items = @($item)
        missing = @($miss)
        warnings = @($warn)
        provenance = @($provenance)
    }
    return $envelope
}

# ============================================================================
#  P3b  collection-audit  (followed UGC seasons + followed favorites folders)
# ============================================================================
function Invoke-CollectionAudit {
    # Inputs (both written by collect.ps1 -Collections / -CollectionDetails):
    #   <DataRoot>\<CollectionDir>\collected.jsonl   one row per currently followed
    #                                                 collection/folder (snapshot)
    #   <DataRoot>\<CollectionDir>\<season_id>.jsonl  detail snapshot of a type-21
    #                                                 season (line1 kind=season, rest media)
    #   <DataRoot>\<CollectionDir>\runs.jsonl        append-only run log (optional)
    $colDir = Join-Path $DataRoot $CollectionDir
    $snapPath = Join-Path $colDir 'collected.jsonl'
    if (-not (Test-Path -LiteralPath $snapPath)) {
        throw ("collections snapshot not found: " + $snapPath + " (run collect.ps1 -Collections first)")
    }
    $rows = New-Object System.Collections.ArrayList
    $badLines = 0
    foreach ($line in [System.IO.File]::ReadLines($snapPath, [System.Text.Encoding]::UTF8)) {
        if (-not $line.Trim()) { continue }
        try { $o = $line | ConvertFrom-Json } catch { $badLines++; continue }
        [void]$rows.Add($o)
    }

    $idSet = New-Object 'System.Collections.Generic.HashSet[string]'
    $typeCounts = [ordered]@{}
    $maxSeenDto = $null
    $minFirstDto = $null
    $detailBadLines = 0
    $wrap = New-Object System.Collections.ArrayList

    $invalidCount = 0; $invalidFlag = 0; $invalidDetail = 0
    $dormantCount = 0; $emptyCount = 0
    $ugcSeasons = 0; $folders = 0; $otherTypes = 0
    $mediaTotal = 0L; $mediaFetchedTotal = 0L
    $withDetails = 0; $detailMissing = 0; $detailRefused = 0; $detailMismatch = 0; $detailCountDiff = 0
    $detailMalformed = 0; $detailIncompleteCount = 0
    $maxDetailObs = $null
    $mtimeMissing = 0

    foreach ($r in $rows) {
        $id = ConvertTo-IdText $r.id
        if (-not $id) { continue }
        if (-not $idSet.Add($id)) { continue }
        $type = 0; try { $type = [int]$r.type } catch { }
        $typeKey = [string]$type
        if ($typeCounts.Contains($typeKey)) { $typeCounts[$typeKey] = $typeCounts[$typeKey] + 1 } else { $typeCounts[$typeKey] = 1 }
        if ($type -eq 21) { $ugcSeasons++ } elseif ($type -eq 11) { $folders++ } else { $otherTypes++ }

        $attr = 0; try { $attr = [int]$r.attr } catch { }
        $state = 0; try { $state = [int]$r.state } catch { }
        $mediaCount = 0; try { $mediaCount = [int]$r.media_count } catch { }
        $viewCount = 0L; try { $viewCount = [long]$r.view_count } catch { }
        $mtime = 0L; try { $mtime = [long]$r.mtime } catch { }
        $mtimeDto = ConvertFrom-UnixSeconds $mtime
        $days = $null
        if ($null -ne $mtimeDto) { $days = Get-DaysSince $nowDto $mtimeDto } else { $mtimeMissing++ }
        $seenDto = ConvertTo-Dto ([string]$r.last_seen_at)
        if ($seenDto -and ($null -eq $maxSeenDto -or $seenDto -gt $maxSeenDto)) { $maxSeenDto = $seenDto }
        $firstDto = ConvertTo-Dto ([string]$r.first_seen_at)
        if ($firstDto -and ($null -eq $minFirstDto -or $firstDto -lt $minFirstDto)) { $minFirstDto = $firstDto }

        $attrInvalid = (((($attr % 2) + 2) % 2) -eq 1) -or ($state -eq 1)

        # detail snapshot (type 21 only)
        $dObs = $null; $dCode = $null; $dMsg = ''; $dFetched = $null; $dDeclared = $null
        $mFetched = $null; $lastItemDto = $null; $detailPresent = $false
        $detailShapeBad = $false
        if ($type -eq 21) {
            $df = Join-Path $colDir ($id + '.jsonl')
            if (Test-Path -LiteralPath $df) {
                $headerOk = $false
                $firstLine = $true
                $cntMedia = 0
                foreach ($dl in [System.IO.File]::ReadLines($df, [System.Text.Encoding]::UTF8)) {
                    if (-not $dl.Trim()) { continue }
                    try { $d = $dl | ConvertFrom-Json } catch { $detailBadLines++; continue }
                    if ($firstLine) {
                        $firstLine = $false
                        $codeParsed = $false
                        if ($null -ne $d.code) { $tmpCode = 0; if ([int]::TryParse([string]$d.code, [ref]$tmpCode)) { $dCode = $tmpCode; $codeParsed = $true } }
                        # A header is readable only when it is a season record for THIS id
                        # AND carries a parseable integer code; a missing/non-numeric code is
                        # an unreadable snapshot (never treated as success or as keep).
                        if ($codeParsed -and [string]$d.kind -eq 'season' -and (ConvertTo-IdText $d.id) -eq $id) { $headerOk = $true }
                        $dMsg = [string]$d.message
                        $dObs = ConvertTo-Dto ([string]$d.observed_at)
                        if ($null -ne $d.fetched) { try { $dFetched = [int]$d.fetched } catch { } }
                        if ($null -ne $d.media_count) { try { $dDeclared = [int]$d.media_count } catch { } }
                        continue
                    }
                    if ([string]$d.kind -eq 'media') {
                        $cntMedia++
                        $pt = 0L; try { $pt = [long]$d.pubtime } catch { }
                        if ($pt -gt 0) { $pd = ConvertFrom-UnixSeconds $pt; if ($pd -and ($null -eq $lastItemDto -or $pd -gt $lastItemDto)) { $lastItemDto = $pd } }
                    }
                }
                if ($headerOk) {
                    $detailPresent = $true
                    if ($null -ne $dCode -and $dCode -eq 0) { $mFetched = $cntMedia } else { $mFetched = $null }
                    if ($dObs -and ($null -eq $maxDetailObs -or $dObs -gt $maxDetailObs)) { $maxDetailObs = $dObs }
                } else {
                    $detailShapeBad = $true
                }
            }
        }

        $detailBad = ($dCode -ne $null -and $dCode -ne 0)
        $invalid = $attrInvalid -or $detailBad
        $dormant = ($null -ne $days -and $days -gt $StaleDays -and -not $invalid)
        $empty = ($mediaCount -eq 0)

        if ($invalid) { $invalidCount++ }
        if ($attrInvalid) { $invalidFlag++ }
        if ($detailBad) { $invalidDetail++ }
        if ($dormant) { $dormantCount++ }
        if ($empty) { $emptyCount++ }
        $mediaTotal += $mediaCount
        $detailIncomplete = $false
        if ($null -ne $mFetched) {
            $mediaFetchedTotal += $mFetched
            $withDetails++
            if ($null -eq $dDeclared) { $detailMismatch++; $detailIncomplete = $true }
            elseif ($mFetched -ne $dDeclared) { $detailMismatch++; $detailIncomplete = $true }
            if ($mFetched -ne $mediaCount) { $detailCountDiff++ }
        } elseif ($detailBad) { $detailRefused++ }
        if ($type -eq 21 -and -not $detailPresent -and -not $detailShapeBad) { $detailMissing++ }
        if ($type -eq 21 -and $detailShapeBad) { $detailMalformed++ }
        if ($detailIncomplete) { $detailIncompleteCount++ }

        $listVsDetail = ($type -eq 21 -and $null -ne $mFetched -and $mFetched -ne $mediaCount)
        $needsFetch = ($type -eq 21 -and ((-not $detailPresent) -or $detailShapeBad))
        $needsRefetch = ($type -eq 21 -and $detailPresent -and ($detailIncomplete -or $listVsDetail))

        $reasons = New-Object System.Collections.ArrayList
        if ($attrInvalid) { [void]$reasons.Add('bilibili-flag: attr bit0 or state==1') }
        if ($detailBad) { [void]$reasons.Add(('detail-refusal: code ' + [string]$dCode)) }
        if ($detailShapeBad) { [void]$reasons.Add('detail-unreadable: header lacks a parseable code or is not a kind=season record for this id') }

        $acts = New-Object System.Collections.ArrayList
        if ($invalid) { [void]$acts.Add('review-invalid') }
        elseif ($empty) { [void]$acts.Add('review-empty') }
        elseif ($dormant) { [void]$acts.Add('review-dormant') }
        elseif (-not ($needsFetch -or $needsRefetch -or $detailShapeBad)) { [void]$acts.Add('keep') }
        if ($needsFetch) { [void]$acts.Add('fetch-details') }
        if ($needsRefetch) { [void]$acts.Add('refetch-details') }

        $detailsObj = $null
        if ($detailPresent) {
            $completeFlag = $null
            if ($null -ne $mFetched) {
                # complete is TRUE only when a non-negative declared media_count exists AND equals fetched.
                $completeFlag = ($null -ne $dDeclared -and $dDeclared -ge 0 -and $mFetched -eq $dDeclared)
            }
            $detailsObj = [ordered]@{
                observedAt = Format-Iso $dObs
                code = $dCode
                message = $dMsg
                mediaCount = $dDeclared
                fetched = $mFetched
                complete = $completeFlag
                lastItemAt = Format-Iso $lastItemDto
            }
        }

        $ctime = 0L; try { $ctime = [long]$r.ctime } catch { }
        $typeLabel = 'other'
        if ($type -eq 21) { $typeLabel = 'ugcSeason' } elseif ($type -eq 11) { $typeLabel = 'folder' }

        $item = [ordered]@{
            id = $id
            title = [string]$r.title
            type = $type
            typeLabel = $typeLabel
            upper = [ordered]@{ mid = ConvertTo-IdText $r.upper_mid; name = [string]$r.upper_name }
            attr = $attr
            attrDesc = [string]$r.attr_desc
            state = $state
            invalid = $invalid
            invalidReasons = @($reasons)
            mediaCount = $mediaCount
            mediaFetched = $mFetched
            mediaComplete = $(if ($null -ne $detailsObj) { $detailsObj.complete } else { $null })
            createdAt = Format-Iso (ConvertFrom-UnixSeconds $ctime)
            updatedAt = Format-Iso $mtimeDto
            daysSinceUpdate = $days
            dormant = $dormant
            empty = $empty
            lastItemAt = Format-Iso $lastItemDto
            daysSinceLastItem = $(if ($lastItemDto) { Get-DaysSince $nowDto $lastItemDto } else { $null })
            details = $detailsObj
            viewCount = $viewCount
            firstSeenAt = [string]$r.first_seen_at
            lastSeenAt = [string]$r.last_seen_at
            suggestedActions = @($acts)
        }
        $prio = 3
        if ($invalid) { $prio = 0 } elseif ($dormant) { $prio = 1 } elseif ($empty) { $prio = 2 } elseif ($needsFetch -or $needsRefetch -or $detailShapeBad) { $prio = 2 }
        $negDays = 1000000000
        if ($null -ne $days) { $negDays = -1 * [int]$days }
        [void]$wrap.Add([pscustomobject]@{ prio = $prio; negDays = $negDays; idKey = $id; item = $item })
    }

    $sorted = @($wrap | Sort-Object @{Expression = { $_.prio }; Ascending = $true}, @{Expression = { $_.negDays }; Ascending = $true}, @{Expression = { $_.idKey }; Ascending = $true})
    $items = @()
    foreach ($w in $sorted) { $items += $w.item }

    # last list-crawl run from runs.jsonl (optional)
    $lastRunAt = $null; $lastRunOk = $null; $lastRunNew = $null; $lastRunDropped = $null
    $runsPath = Join-Path $colDir 'runs.jsonl'
    if (Test-Path -LiteralPath $runsPath) {
        $lastCol = $null
        foreach ($rl in [System.IO.File]::ReadLines($runsPath, [System.Text.Encoding]::UTF8)) {
            if (-not $rl.Trim()) { continue }
            try { $ro = $rl | ConvertFrom-Json } catch { continue }
            if ([string]$ro.mode -eq 'collections') { $lastCol = $ro }
        }
        if ($lastCol) {
            $lastRunAt = [string]$lastCol.run_at
            $lastRunOk = [bool]$lastCol.ok
            if ($null -ne $lastCol.PSObject.Properties['new']) { $lastRunNew = [int]$lastCol.new }
            if ($null -ne $lastCol.PSObject.Properties['dropped']) { $lastRunDropped = [int]$lastCol.dropped }
        }
    }

    $summary = [ordered]@{
        total = $idSet.Count
        ugcSeasons = $ugcSeasons
        folders = $folders
        otherTypes = $otherTypes
        typeCounts = $typeCounts
        invalid = $invalidCount
        invalidByFlag = $invalidFlag
        invalidByDetailRefusal = $invalidDetail
        dormant = $dormantCount
        empty = $emptyCount
        staleDays = $StaleDays
        mediaTotal = $mediaTotal
        mediaFetched = $mediaFetchedTotal
        detailsAvailable = $withDetails
        detailsMissingAmongUgcSeasons = $detailMissing
        detailsRefused = $detailRefused
        detailsMalformed = $detailMalformed
        detailsIncomplete = $detailIncompleteCount
        detailCountMismatch = $detailMismatch
        listVsDetailCountDiff = $detailCountDiff
        returned = $items.Count
        lastRunAt = $lastRunAt
        lastRunOk = $lastRunOk
        lastRunNew = $lastRunNew
        lastRunDropped = $lastRunDropped
        rule = 'invalid = (attr bit0 set, i.e. odd attr) OR state==1 OR detail snapshot code!=0; dormant = daysSinceUpdate > staleDays (only when mtime>0 and not invalid); empty = mediaCount==0 from list; mediaCount from list snapshot, mediaFetched from detail snapshot; type21=ugcSeason, type11=folder; needs-detail = UGC season without a readable kind=season header, or detail media fetched != declared media_count or != list mediaCount (actions fetch-details / refetch-details, never keep); items sorted invalid, dormant, needs-detail/empty, others, each by daysSinceUpdate desc then id asc (id tie-break is lexicographic string order, not numeric).'
    }

    $miss = New-Object System.Collections.ArrayList
    if ($detailMissing -gt 0) { [void]$miss.Add([ordered]@{ field = 'details'; reason = 'no detail snapshot for these UGC seasons yet (run collect.ps1 -CollectionDetails)'; affected = $detailMissing }) }
    if ($detailRefused -gt 0) { [void]$miss.Add([ordered]@{ field = 'details.refused'; reason = 'detail fetch was refused by the API (e.g. -404); see items[].details.code'; affected = $detailRefused }) }
    if ($detailMalformed -gt 0) { [void]$miss.Add([ordered]@{ field = 'details.unreadable'; reason = 'detail file exists but its first line is not a kind=season header for this id (or the file is empty); rerun collect.ps1 -CollectionDetails'; affected = $detailMalformed }) }
    if ($detailIncompleteCount -gt 0) { [void]$miss.Add([ordered]@{ field = 'details.incomplete'; reason = 'detail snapshot media count does not equal declared info.media_count (or declared count is missing); refetch that season'; affected = $detailIncompleteCount }) }
    if ($mtimeMissing -gt 0) { [void]$miss.Add([ordered]@{ field = 'updatedAt'; reason = 'collection mtime is 0/absent in the list API response (usually invalid items)'; affected = $mtimeMissing }) }
    $ctimeMissing = 0
    foreach ($w in $wrap) { if ($null -eq $w.item.createdAt) { $ctimeMissing++ } }
    if ($ctimeMissing -gt 0) { [void]$miss.Add([ordered]@{ field = 'createdAt'; reason = 'collection ctime is 0/absent in the list API response'; affected = $ctimeMissing }) }

    $warn = New-Object System.Collections.ArrayList
    [void]$warn.Add('Read-only audit of the local collections snapshot; nothing is changed on Bilibili.')
    [void]$warn.Add('invalid is derived from Bilibili flags: attr bit0 (odd attr) or state==1; attr carries other bits too (2/22/54 seen on still-valid type-11 folders), raw attr is kept and attrDesc may be empty.')
    [void]$warn.Add('mtime is the collection last-modified time reported by the list API; daysSinceUpdate uses it, mtime=0 gives null. dormant uses -StaleDays (' + $StaleDays + ').')
    [void]$warn.Add('mediaCount is from the list snapshot, mediaFetched from the detail snapshot; if they differ the two snapshots may be from different times (see listVsDetailCountDiff).')
    [void]$warn.Add('Only collections/folders currently followed by this account are listed; items dropped since the previous snapshot are counted in lastRunDropped, not kept as rows.')
    if ($badLines -gt 0) { [void]$warn.Add('malformed/skipped json lines: ' + $badLines) }
    if ($detailBadLines -gt 0) { [void]$warn.Add('malformed/skipped detail json lines: ' + $detailBadLines) }

    $dataAsOf = [ordered]@{ collections = Format-Iso $maxSeenDto; details = Format-Iso $maxDetailObs }
    $prov = New-Object System.Collections.ArrayList
    [void]$prov.Add(($CollectionDir.TrimEnd('\', '/') + '\collected.jsonl'))
    [void]$prov.Add(($CollectionDir.TrimEnd('\', '/') + '\<season_id>.jsonl'))

    $envelope = [ordered]@{
        schema = 'bili-preset/0.1'
        preset = 'collection-audit'
        generatedAt = $generatedAt
        window = $null
        dataAsOf = $dataAsOf
        denominator = [ordered]@{
            unit = 'collection-id'; keyRule = 'id as string (collection/folder id)'
            rawRows = $rows.Count; afterDedup = $idSet.Count
        }
        summary = $summary
        items = @($items)
        missing = @($miss)
        warnings = @($warn)
        provenance = @($prov)
    }
    return $envelope
}

# ============================================================================
#  dispatch
# ============================================================================
function Invoke-SpecialFollowSeat {
    # P5 special-follow seat audit (T3 consumer). All inputs local/read-only:
    #   <Follow>\members.jsonl             seats = special tag name (4 CJK chars) or tagid=-10
    #   <Dynamic>\*.jsonl                  merged dynamics archive (ts per item)
    #   <Dynamic>\<per-UP dir>\<mid>.json  per-UP check snapshot from collect.ps1 -UpDynamics
    #   <WatchUp>\updates.jsonl            uploads for WatchUps (optional; lastPostAt)
    $spTag = ([string]([char]0x7279)) + ([string]([char]0x522b)) + ([string]([char]0x5173)) + ([string]([char]0x6ce8))
    $membersPath = Join-Path (Join-Path $DataRoot $FollowDir) 'members.jsonl'
    if (-not (Test-Path -LiteralPath $membersPath)) { throw ("members.jsonl not found: " + $membersPath) }
    $special = New-Object System.Collections.ArrayList
    $others = New-Object System.Collections.ArrayList
    $badMembers = 0
    $seenSpMid = @{}
    foreach ($line in [System.IO.File]::ReadLines($membersPath, [System.Text.Encoding]::UTF8)) {
        if (-not $line.Trim()) { continue }
        try { $m = $line | ConvertFrom-Json } catch { $badMembers++; continue }
        $mid = ConvertTo-IdText $m.mid
        if (-not $mid) { $badMembers++; continue }
        $isSp = ([string]$m.tag -eq $spTag)
        if (-not $isSp) { try { if ([int]$m.tagid -eq -10) { $isSp = $true } } catch { } }
        if ($isSp -and $seenSpMid.ContainsKey($mid)) { continue }
        if ($isSp) { $seenSpMid[$mid] = 1 }
        $ft = 0L; try { $ft = [long]$m.follow_time } catch { }
        if ($ft -lt 0) { $ft = 0 }
        $rec = [ordered]@{ mid = $mid; uname = [string]$m.uname; tag = [string]$m.tag; followTime = $(if ($ft -gt 0) { $ft } else { $null }) }
        if ($isSp) { [void]$special.Add($rec) } else { [void]$others.Add($rec) }
    }
    if ($special.Count -eq 0) { throw ("no special-follow members found in " + $membersPath) }
    # A mid can sit in several groups at once (special-follow seat + a topic group).
    # Such a member is already a seat and must never be offered as a candidate.
    $specialSet = @{}
    foreach ($sp0 in $special) { $specialSet[[string]$sp0.mid] = 1 }

    $dynDir = Join-Path $DataRoot $DynamicDir
    $byDir = Join-Path $dynDir ([string][char]0x6309 + 'UP')
    $archById = @{}
    $badDyn = 0; $dynRows = 0; $maxArchTs = 0L
    if (Test-Path -LiteralPath $dynDir) {
        foreach ($df in @(Get-ChildItem -LiteralPath $dynDir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)) {
            foreach ($dl in [System.IO.File]::ReadLines($df.FullName, [System.Text.Encoding]::UTF8)) {
                if (-not $dl.Trim()) { continue }
                try { $d = $dl | ConvertFrom-Json } catch { $badDyn++; continue }
                $dm = ConvertTo-IdText $d.mid
                if (-not $dm) { continue }
                $dynRows++
                $ts = 0L; try { $ts = [long]$d.ts } catch { }
                if ($ts -le 0) { continue }
                if ($ts -gt $maxArchTs) { $maxArchTs = $ts }
                $cur = $archById[$dm]
                if ($null -eq $cur) { $archById[$dm] = @{ ts = $ts; title = [string]$d.title; id = [string]$d.id; count = 1 } }
                else {
                    $cur.count = [int]$cur.count + 1
                    if ($ts -gt [long]$cur.ts) { $cur.ts = $ts; $cur.title = [string]$d.title; $cur.id = [string]$d.id }
                    $archById[$dm] = $cur
                }
            }
        }
    }

    $updatesPath = Join-Path (Join-Path $DataRoot $WatchUpDir) 'updates.jsonl'
    $updatesExists = Test-Path -LiteralPath $updatesPath
    $postsByMid = @{}; $badPosts = 0; $maxPostTs = 0L
    if ($updatesExists) {
        foreach ($ul in [System.IO.File]::ReadLines($updatesPath, [System.Text.Encoding]::UTF8)) {
            if (-not $ul.Trim()) { continue }
            try { $u = $ul | ConvertFrom-Json } catch { $badPosts++; continue }
            $um = ConvertTo-IdText $u.mid
            if (-not $um) { continue }
            $cts = 0L; try { $cts = [long]$u.created } catch { }
            if ($cts -le 0) { continue }
            if ($cts -gt $maxPostTs) { $maxPostTs = $cts }
            $curP = $postsByMid[$um]
            if ($null -eq $curP -or $cts -gt [long]$curP.ts) { $postsByMid[$um] = @{ ts = $cts; title = [string]$u.title; bvid = [string]$u.bvid } }
        }
    }

    $obsCount = 0; $unobservedSeats = 0; $noSnapCount = 0; $failedCheckCount = 0; $stateCheckFailed = 0
    $actCount = 0; $idleCount = 0; $missCount = 0; $emptyObs = 0; $staleCheck = 0; $postsCovered = 0
    $maxCheckedDto = $null; $maxSnapTs = 0L
    $wrap = New-Object System.Collections.ArrayList
    foreach ($sp in $special) {
        $mid = [string]$sp.mid
        $sfile = Join-Path $byDir ($mid + '.json')
        $hasSnap = Test-Path -LiteralPath $sfile
        $snap = $null; $snapOk = $false; $snapUnreadable = $false
        $checkedDto = $null; $checkedAt = $null
        if ($hasSnap) {
            try { $snap = [System.IO.File]::ReadAllText($sfile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $snap = $null }
            if ($null -eq $snap) { $snapUnreadable = $true }
            else {
                # Semantic validation: a snapshot is usable only when schema, mid,
                # checked_at (parseable), ok (real boolean) and last_dynamic_ts (null
                # or a positive integer when ok=true) all hold. A syntactically valid
                # JSON with wrong semantics is NOT treated as an observed seat.
                $schemaOk = ([string]$snap.schema -eq 'bili-up-dynamics/0.1')
                $idOk = ((ConvertTo-IdText $snap.mid) -eq $mid)
                $checkedDto = ConvertTo-Dto ([string]$snap.checked_at)
                $okFieldOk = ($snap.ok -is [bool])
                $lastShapeOk = $true
                if ($snap.ok -eq $true -and $null -ne $snap.last_dynamic_ts) {
                    $tsProbe = 0L
                    if (-not [long]::TryParse([string]$snap.last_dynamic_ts, [ref]$tsProbe) -or $tsProbe -le 0) { $lastShapeOk = $false }
                }
                if ($schemaOk -and $idOk -and $checkedDto -and $okFieldOk -and $lastShapeOk) { $snapOk = ($snap.ok -eq $true) }
                else { $snapUnreadable = $true }
            }
        }
        if ($checkedDto) {
            $checkedAt = Format-Iso $checkedDto
            if ($checkedDto -and ($null -eq $maxCheckedDto -or $checkedDto -gt $maxCheckedDto)) { $maxCheckedDto = $checkedDto }
        }
        $daysSinceCheck = $null; if ($checkedDto) { $daysSinceCheck = Get-DaysSince $nowDto $checkedDto }
        $snapTs = 0L
        if ($snapOk -and $null -ne $snap.last_dynamic_ts) { [void][long]::TryParse([string]$snap.last_dynamic_ts, [ref]$snapTs) }
        if ($snapTs -gt $maxSnapTs) { $maxSnapTs = $snapTs }
        $arch = $archById[$mid]; $archTs = 0L; if ($arch) { $archTs = [long]$arch.ts }
        $lastTs = [Math]::Max($snapTs, $archTs)
        $lastSrc = $null; $lastTitle = ''; $lastId = ''
        if ($lastTs -gt 0) {
            if ($snapTs -ge $archTs -and $snapTs -gt 0) { $lastSrc = 'snapshot'; $lastTitle = [string]$snap.last_dynamic_title; $lastId = [string]$snap.last_dynamic_id }
            else { $lastSrc = 'archive'; if ($arch) { $lastTitle = [string]$arch.title; $lastId = [string]$arch.id } }
        }
        $lastDto = ConvertFrom-UnixSeconds $lastTs
        $lastAt = Format-Iso $lastDto
        $daysLast = $null; if ($null -ne $lastDto) { $daysLast = Get-DaysSince $nowDto $lastDto }
        $observed = ($hasSnap -and $snapOk)
        $errText = $null
        if (-not $hasSnap) { $errText = 'no per-UP snapshot (run collect.ps1 -UpDynamics)' }
        elseif ($snapUnreadable) { $errText = 'per-UP snapshot unreadable or invalid (schema/mid/checked_at/ok/last_dynamic_ts failed validation)' }
        elseif (-not $observed) { $errText = [string]$snap.error; if (-not $errText) { $errText = 'per-UP snapshot not ok' } }
        $state = 'unobserved'
        if ($observed) {
            if ($null -ne $daysLast) { if ($daysLast -gt $MissingDays) { $state = 'missing' } elseif ($daysLast -gt $IdleDays) { $state = 'idle' } else { $state = 'active' } }
            else { $state = 'observed-empty' }
        } elseif ($null -ne $daysLast) { $state = 'check-failed' }
        $act = 'keep'; $riskLabel = 'active'
        if ($state -eq 'missing') { $act = 'review-seat'; $riskLabel = 'missing' }
        elseif ($state -eq 'idle') { $act = 'watch'; $riskLabel = 'idle' }
        elseif ($state -eq 'active') { $act = 'keep'; $riskLabel = 'active' }
        elseif ($state -eq 'observed-empty') { $act = 'check-more-pages'; $riskLabel = 'observed-no-dynamics' }
        elseif ($state -eq 'check-failed') { $act = 'retry-collect'; $riskLabel = 'check-failed' }
        else { $act = 'collect-dynamics'; $riskLabel = 'unobserved' }
        if ($observed) { $obsCount++ } else { $unobservedSeats++ }
        if (-not $hasSnap) { $noSnapCount++ } elseif (-not $snapOk) { $failedCheckCount++ }
        if ($state -eq 'check-failed') { $stateCheckFailed++ }
        if ($state -eq 'missing') { $missCount++ } elseif ($state -eq 'idle') { $idleCount++ } elseif ($state -eq 'active') { $actCount++ } elseif ($state -eq 'observed-empty') { $emptyObs++ }
        $checkStale = $false; if ($observed -and $null -ne $daysSinceCheck -and $daysSinceCheck -gt $IdleDays) { $checkStale = $true; $staleCheck++ }

        $pinfo = $postsByMid[$mid]
        $postDto = $null; $pTitle = ''; $pBvid = ''
        if ($pinfo) { $postDto = ConvertFrom-UnixSeconds ([long]$pinfo.ts); $pTitle = [string]$pinfo.title; $pBvid = [string]$pinfo.bvid; $postsCovered++ }
        $daysSincePost = $null; if ($postDto) { $daysSincePost = Get-DaysSince $nowDto $postDto }

        $recent3 = @()
        if ($snapOk -and $snap.recent_dynamics) {
            foreach ($rd in @($snap.recent_dynamics | Select-Object -First 3)) {
                $rts = 0L; try { $rts = [long]$rd.ts } catch { }
                $recent3 += [ordered]@{ id = [string]$rd.id; title = [string]$rd.title; type = [string]$rd.type; at = (Format-Iso (ConvertFrom-UnixSeconds $rts)) }
            }
        }
        $followDto = $null; if ($sp.followTime) { $followDto = ConvertFrom-UnixSeconds $sp.followTime }
        $daysSinceFollow = $null; if ($followDto) { $daysSinceFollow = Get-DaysSince $nowDto $followDto }

        $it = [ordered]@{
            mid = $mid; uname = [string]$sp.uname; tag = [string]$sp.tag; url = ('https://space.bilibili.com/' + $mid); seat = $true
            followedAt = (Format-Iso $followDto); followTime = $sp.followTime; daysSinceFollow = $daysSinceFollow
            observed = $observed; dynamicState = $state; riskLabel = $riskLabel; suggestedActions = @($act)
            checkedAt = $checkedAt; daysSinceCheck = $daysSinceCheck; checkStale = $checkStale
            code = $(if ($snap -and -not $snapUnreadable) { $snap.code } else { $null }); error = $errText
            pagesFetched = $(if ($snapOk -and $snap) { $snap.pages_fetched } else { $null })
            hasMore = $(if ($snapOk -and $snap) { $snap.has_more } else { $null })
            fetchedCount = $(if ($snapOk -and $snap) { $snap.fetched_count } else { $null })
            lastDynamicAt = $lastAt; daysSinceLastDynamic = $daysLast; lastDynamicTitle = $lastTitle; lastDynamicId = $lastId; lastDynamicSource = $lastSrc
            archiveDynamicsCount = $(if ($arch) { [int]$arch.count } else { 0 })
            recentDynamics = @($recent3)
            lastPostAt = (Format-Iso $postDto); daysSinceLastPost = $daysSincePost; postsTracked = $updatesExists; lastPostTitle = $pTitle; lastPostBvid = $pBvid
        }
        $prio = 5
        if ($state -eq 'missing') { $prio = 0 } elseif ($state -eq 'idle') { $prio = 1 } elseif ($state -eq 'unobserved') { $prio = 2 } elseif ($state -eq 'check-failed') { $prio = 3 } elseif ($state -eq 'observed-empty') { $prio = 4 }
        $nd = 1000000000; if ($null -ne $daysLast) { $nd = -[int]$daysLast }
        [void]$wrap.Add([pscustomobject]@{ item = $it; prio = $prio; negDays = $nd })
    }
    $sorted = @($wrap | Sort-Object -Property @{ Expression = { $_.prio }; Descending = $false }, @{ Expression = { $_.negDays }; Descending = $false }, @{ Expression = { $_.item.mid }; Descending = $false })
    $items = @($sorted | ForEach-Object { $_.item })

    $candAll = @()
    $seenCand = @{}
    foreach ($o in $others) {
        $om = [string]$o.mid; if ($specialSet.ContainsKey($om)) { continue }
        if ($seenCand.ContainsKey($om)) { continue }
        $a = $archById[$om]; if (-not $a) { continue }
        $odto = ConvertFrom-UnixSeconds ([long]$a.ts); if (-not $odto) { continue }
        $odd = Get-DaysSince $nowDto $odto
        if ($odd -le $CandidateDays) { $seenCand[$om] = 1; $candAll += [ordered]@{ mid = $om; uname = [string]$o.uname; tag = [string]$o.tag; lastDynamicAt = (Format-Iso $odto); daysSinceLastDynamic = $odd; lastDynamicTitle = [string]$a.title } }
    }
    $candTotal = @($candAll).Count
    $candidates = @($candAll | Sort-Object -Property @{ Expression = { $_.daysSinceLastDynamic }; Descending = $false }, @{ Expression = { $_.mid }; Descending = $false } | Select-Object -First ([Math]::Max(1, $Samples)))

    $summary = [ordered]@{
        seats = $special.Count
        observedSeats = $obsCount
        unobservedSeats = $unobservedSeats
        activeSeats = $actCount
        idleSeats = $idleCount
        missingSeats = $missCount
        observedEmptySeats = $emptyObs
        vacateCandidates = $missCount
        watchList = $idleCount
        failedCheckSeats = $stateCheckFailed
        failedSnapshots = $failedCheckCount
        missingSnapshotSeats = $noSnapCount
        staleCheckSeats = $staleCheck
        candidatesActive = $candTotal
        candidatesReturned = @($candidates).Count
        idleDays = $IdleDays
        missingDays = $MissingDays
        candidateDays = $CandidateDays
        dynamicsRows = $dynRows
        dynamicsBadLines = $badDyn
        membersBadLines = $badMembers
        postsTrackedSeats = $postsCovered
        postsFileExists = $updatesExists
        rule = 'seat state = from successful per-UP dynamics snapshot (ok) + merged dynamics archive: active when daysSinceLastDynamic <= idleDays; idle when > idleDays; missing when > missingDays; observed-empty when the successful check returned no dynamics; unobserved when no successful check and no archived dynamic; check-failed when the latest check failed but an older archived dynamic exists. Only observed seats can become vacate candidates (missing); unobserved is never counted as inactive. Candidate seats = non-special followed members with observed dynamics within candidateDays.'
        sorting = 'missing, idle, unobserved, check-failed, observed-empty, active; then daysSinceLastDynamic desc, then mid string ascending'
    }

    $miss = New-Object System.Collections.ArrayList
    if ($noSnapCount -gt 0) { [void]$miss.Add([ordered]@{ field = 'dynamics-snapshots'; reason = 'no per-UP dynamics snapshot for these seats (run collect.ps1 -UpDynamics)'; affected = $noSnapCount }) }
    if ($failedCheckCount -gt 0) { [void]$miss.Add([ordered]@{ field = 'dynamics-errors'; reason = 'latest per-UP dynamics check failed; see items[].error and items[].code'; affected = $failedCheckCount }) }
    if (-not $updatesExists) { [void]$miss.Add([ordered]@{ field = 'posts'; reason = ('updates file not found: ' + (Join-Path $WatchUpDir 'updates.jsonl') + '; lastPostAt is null'); affected = $special.Count }) }
    if ($candTotal -eq 0) { [void]$miss.Add([ordered]@{ field = 'candidates'; reason = 'no non-special followed member with observed recent dynamics'; affected = 0 }) }

    $warn = New-Object System.Collections.ArrayList
    [void]$warn.Add('Read-only seat audit; nothing is changed on Bilibili. Removing a seat from the special-follow list is a manual decision.')
    [void]$warn.Add('Dynamics is the primary activity signal confirmed for P5. Not seeing dynamics is not proof that an UP never posts.')
    [void]$warn.Add('unobserved / check-failed seats are data gaps, not evidence of inactivity; they are never counted as vacate candidates.')
    [void]$warn.Add('daysSinceLastDynamic uses the latest observed dynamic timestamp (per-UP snapshot or merged archive) relative to -Now; it is not the UP''s actual status.')
    [void]$warn.Add('Style-shift and suspected-sell-off markers are NOT computed: they need a content baseline that this preset does not have.')
    [void]$warn.Add('Seat advice only; the 68-seat limit is enforced by the platform, not by this preset.')
    if ($staleCheck -gt 0) { [void]$warn.Add('some per-UP snapshots are older than idleDays (' + $IdleDays + '); consider re-running collect.ps1 -UpDynamics') }
    if ($badDyn -gt 0) { [void]$warn.Add('malformed dynamics lines skipped: ' + $badDyn) }
    if ($badPosts -gt 0) { [void]$warn.Add('malformed upload update lines skipped: ' + $badPosts) }
    if ($badMembers -gt 0) { [void]$warn.Add('malformed member lines skipped: ' + $badMembers) }

    $maxDynTs = [Math]::Max($maxArchTs, $maxSnapTs)
    $dataAsOf = [ordered]@{ dynamics = (Format-Iso (ConvertFrom-UnixSeconds $maxDynTs)); checkedAt = (Format-Iso $maxCheckedDto); posts = (Format-Iso (ConvertFrom-UnixSeconds $maxPostTs)) }
    $prov = New-Object System.Collections.ArrayList
    [void]$prov.Add(($FollowDir.TrimEnd('\', '/') + '\members.jsonl'))
    [void]$prov.Add(($DynamicDir.TrimEnd('\', '/') + '\*.jsonl'))
    [void]$prov.Add(($DynamicDir.TrimEnd('\', '/') + '\' + [string][char]0x6309 + 'UP\<mid>.json'))
    [void]$prov.Add(($WatchUpDir.TrimEnd('\', '/') + '\updates.jsonl'))

    return [ordered]@{
        schema = 'bili-preset/0.1'
        preset = 'special-follow-seat'
        generatedAt = $generatedAt
        window = $null
        dataAsOf = $dataAsOf
        denominator = [ordered]@{
            unit = 'special-follow-seat'
            keyRule = 'mid as string from members.jsonl rows with tagid=-10 or the special-follow tag name'
            specialRows = $special.Count
            otherRows = $others.Count
            rawMembers = $special.Count + $others.Count
        }
        summary = $summary
        items = @($items)
        candidates = @($candidates)
        missing = @($miss)
        warnings = @($warn)
        provenance = @($prov)
    }
}

function Invoke-DelayedRevisit {
    # P4 delayed-revisit report (T5 consumer). Pure read-only over the local queue:
    #   <Revisit>\queue.json                 maintained by revisit.ps1 -Mark / -RunDue
    #   <Revisit>\<bvid>\<snapshotId>.json   baseline and due comment snapshots
    # Never calls the network and never writes. A report is only "ready" when the
    # entry is done AND carries a diff computed by revisit.ps1 against its baseline.
    $rvDir = Join-Path $DataRoot $RevisitDir
    $qfile = Join-Path $rvDir 'queue.json'
    if (-not (Test-Path -LiteralPath $qfile)) { throw ('revisit queue not found: ' + $qfile + ' (run revisit.ps1 -Mark <BV>)') }
    try { $queue = [System.IO.File]::ReadAllText($qfile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json }
    catch { throw ('revisit queue unreadable: ' + $qfile) }
    if (-not $queue -or [string]$queue.schema -ne 'bili-revisit-queue/0.1') { throw ('revisit queue schema unsupported: ' + [string]$queue.schema) }
    if ($null -eq $queue.PSObject.Properties['entries'] -or $null -eq $queue.entries) { throw ('revisit queue has no entries: ' + $qfile) }

    $total = 0; $pending = 0; $dueCount = 0; $scheduled = 0; $doneCount = 0; $failedCount = 0; $otherCount = 0; $readyCount = 0
    $dueIds = New-Object System.Collections.ArrayList
    $items = New-Object System.Collections.ArrayList
    $maxAt = $null; $partials = 0; $withNew = 0
    foreach ($e in @($queue.entries)) {
        if ($null -eq $e) { continue }
        $total++
        $st = [string]$e.status
        $dueDto = ConvertTo-Dto ([string]$e.dueAt)
        $daysUntil = $null; if ($dueDto) { $daysUntil = [int][Math]::Ceiling(($dueDto - $nowDto).TotalDays) }
        $latestOk = ($null -ne $e.latest -and [bool]$e.latest.ok)
        $diff = $null
        if ($latestOk -and $null -ne $e.latest.diff) { $diff = $e.latest.diff }
        $reportReady = ($st -eq 'done' -and $null -ne $diff)
        if ($reportReady) { $readyCount++ }
        $actions = New-Object System.Collections.ArrayList
        $rank = 4
        if ($st -eq 'pending') {
            $pending++
            if ($dueDto -and $dueDto -le $nowDto) { $dueCount++; $rank = 0; [void]$dueIds.Add([string]$e.bvid); [void]$actions.Add('run-revisit') }
            else { $scheduled++; $rank = 1; [void]$actions.Add('wait-until-due') }
        } elseif ($st -eq 'done') {
            $doneCount++; $rank = 3
            if ($reportReady) { [void]$actions.Add('read-report') } else { [void]$actions.Add('no-diff-recorded') }
        } elseif ($st -eq 'failed') {
            $failedCount++; $rank = 2; [void]$actions.Add('inspect-error')
        } else { $otherCount++; [void]$actions.Add('inspect-status') }

        $baseOut = $null
        if ($null -ne $e.baseline) {
            $baseOut = [ordered]@{ ok = [bool]$e.baseline.ok; at = [string]$e.baseline.at; snapshotId = [string]$e.baseline.snapshotId; file = [string]$e.baseline.file; commentCount = $e.baseline.commentCount; endReached = $e.baseline.endReached; error = $e.baseline.error }
        }
        $snapAtText = [string]$e.markedAt
        if ($null -ne $e.latest -and $e.latest.at) { $snapAtText = [string]$e.latest.at }
        $atDto = ConvertTo-Dto $snapAtText
        if ($atDto -and ($null -eq $maxAt -or $atDto -gt $maxAt)) { $maxAt = $atDto }
        if ($diff) {
            if ($diff.partialWindow) { $partials++ }
            if ($null -ne $diff.newCount -and [int]$diff.newCount -gt 0) { $withNew++ }
        }
        $rec = [ordered]@{
            __rank = $rank
            __due = [string]$e.dueAt
            id = [string]$e.id
            bvid = [string]$e.bvid
            aid = [string]$e.aid
            title = [string]$e.title
            note = [string]$e.note
            status = $st
            markedAt = [string]$e.markedAt
            dueAt = [string]$e.dueAt
            delaySeconds = $e.delaySeconds
            delayDays = $e.delayDays
            daysUntilDue = $daysUntil
            attempts = $e.attempts
            lastAttemptAt = $e.lastAttemptAt
            lastError = $e.lastError
            reportReady = $reportReady
            baseline = $baseOut
            latest = $diff
            suggestedActions = @($actions)
        }
        [void]$items.Add($rec)
    }
    $sorted = @($items | Sort-Object -Property @{ Expression = { [int]$_.__rank } }, @{ Expression = { [string]$_.__due } }, @{ Expression = { [string]$_.id } })
    foreach ($x in $sorted) { $x.Remove('__rank'); $x.Remove('__due') }

    $summary = [ordered]@{
        total = $total
        pending = $pending
        due = $dueCount
        scheduled = $scheduled
        done = $doneCount
        failed = $failedCount
        otherStatus = $otherCount
        reportsReady = $readyCount
        reportsWithNewComments = $withNew
        partialWindowReports = $partials
        dueBvids = @($dueIds)
        rule = 'pending and dueAt<=now => due (run revisit.ps1 -RunDue); done only when a diff against the mark-time baseline exists; status failed = baseline unusable or diff failed; a failed snapshot fetch or save leaves the entry pending with lastError for a later retry'
    }
    $warn = New-Object System.Collections.ArrayList
    [void]$warn.Add('Counts cover only comments captured in the sampled window during monitoring, not the full site.')
    [void]$warn.Add('Short-delay entries (-DelaySeconds) are acceleration tests; keep them apart from real multi-day conclusions.')
    if ($partials -gt 0) { [void]$warn.Add('some reports have partialWindow=true (the sampled window did not reach the end of the comment list); new/missing counts are lower bounds within that window') }
    [void]$warn.Add('This preset is read-only; run revisit.ps1 -RunDue (anonymous GET) to produce due snapshots and diffs.')
    $prov = New-Object System.Collections.ArrayList
    [void]$prov.Add(($RevisitDir.TrimEnd('\', '/') + '\queue.json'))
    [void]$prov.Add(($RevisitDir.TrimEnd('\', '/') + '\<bvid>\<snapshotId>.json'))

    return [ordered]@{
        schema = 'bili-preset/0.1'
        preset = 'delayed-revisit'
        generatedAt = $generatedAt
        window = $null
        dataAsOf = [ordered]@{ queueUpdatedAt = [string]$queue.updatedAt; latestSnapshotAt = $(if ($maxAt) { Format-Iso $maxAt } else { $null }) }
        denominator = [ordered]@{
            unit = 'revisit-entry'
            keyRule = 'entry id (bvid-<markedAt compact>-<rand>) in queue.json; one entry per mark call'
            entries = $total
        }
        summary = $summary
        items = @($sorted)
        missing = @()
        warnings = @($warn)
        provenance = @($prov)
    }
}

$envelope = $null
if ($Preset -eq 'fav-folder-audit') { $envelope = Invoke-FavFolderAudit }
elseif ($Preset -eq 'weekly-topics') { $envelope = Invoke-WeeklyTopics }
elseif ($Preset -eq 'up-profile') { $envelope = Invoke-UpProfile }
elseif ($Preset -eq 'collection-audit') { $envelope = Invoke-CollectionAudit }
elseif ($Preset -eq 'special-follow-seat') { $envelope = Invoke-SpecialFollowSeat }
elseif ($Preset -eq 'delayed-revisit') { $envelope = Invoke-DelayedRevisit }

# NOTE: do NOT name this variable $Json: PowerShell is case-insensitive and
# the [switch]$Json parameter would be the same variable (string -> switch fails).
$jsonText = $envelope | ConvertTo-Json -Depth 10

if ($OutFile) {
    $outFull = $OutFile
    if (-not [System.IO.Path]::IsPathRooted($outFull)) { $outFull = Join-Path (Get-Location).Path $outFull }
    try { $outFull = [System.IO.Path]::GetFullPath($outFull) } catch { Write-Output ('ERROR: invalid -OutFile path: ' + $OutFile); exit 2 }
    $cmp = [System.StringComparison]::OrdinalIgnoreCase

    # Refuse to overwrite inputs: never write anywhere inside DataRoot, and
    # never replace the config, this script, the favorites master table or
    # any history month file that was read as input.
    $dataRootFull = [System.IO.Path]::GetFullPath($DataRoot).TrimEnd('\', '/')
    if ($outFull -eq $dataRootFull -or $outFull.StartsWith($dataRootFull + '\', $cmp) -or $outFull.StartsWith($dataRootFull + '/', $cmp)) {
        Write-Output ('ERROR: -OutFile must not point inside DataRoot (read-only preset): ' + $outFull); exit 2
    }
    $protected = New-Object System.Collections.ArrayList
    [void]$protected.Add([System.IO.Path]::GetFullPath($cfgPath))
    [void]$protected.Add([System.IO.Path]::GetFullPath($PSCommandPath))
    if ($Preset -eq 'fav-folder-audit') {
        [void]$protected.Add([System.IO.Path]::GetFullPath((Join-Path (Join-Path $DataRoot $FavDir) $MasterFile)))
    }
    elseif ($Preset -eq 'weekly-topics') {
        $histFull = Join-Path $DataRoot $HistoryDir
        if (Test-Path -LiteralPath $histFull) {
            foreach ($hf in @(Get-ChildItem -LiteralPath $histFull -Filter '*.jsonl' -File | Where-Object { $_.Name -match '^\d{4}-\d{2}\.jsonl$' })) {
                [void]$protected.Add([System.IO.Path]::GetFullPath($hf.FullName))
            }
        }
    }
    elseif ($Preset -eq 'collection-audit') {
        $colDirFull = Join-Path $DataRoot $CollectionDir
        if (Test-Path -LiteralPath $colDirFull) {
            foreach ($cf in @(Get-ChildItem -LiteralPath $colDirFull -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)) { [void]$protected.Add([System.IO.Path]::GetFullPath($cf.FullName)) }
        }
    }
    elseif ($Preset -eq 'special-follow-seat') {
        $stInputs = @()
        $stInputs += (Join-Path (Join-Path $DataRoot $FollowDir) 'members.jsonl')
        $stInputs += (Join-Path (Join-Path $DataRoot $WatchUpDir) 'updates.jsonl')
        $stDyn = Join-Path $DataRoot $DynamicDir
        if (Test-Path -LiteralPath $stDyn) {
            $stInputs += @(Get-ChildItem -LiteralPath $stDyn -Filter '*.jsonl' -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName })
            $stBy = Join-Path $stDyn ([string][char]0x6309 + 'UP')
            if (Test-Path -LiteralPath $stBy) { $stInputs += @(Get-ChildItem -LiteralPath $stBy -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }) }
        }
        foreach ($sf in $stInputs) { [void]$protected.Add([System.IO.Path]::GetFullPath([string]$sf)) }
    }
    elseif ($Preset -eq 'delayed-revisit') {
        [void]$protected.Add([System.IO.Path]::GetFullPath((Join-Path (Join-Path $DataRoot $RevisitDir) 'queue.json')))
    }
    elseif ($Preset -eq 'up-profile') {
        # Every file this preset reads is an input and must never be an output.
        $upInputs = @()
        $upInputs += (Join-Path (Join-Path $DataRoot $FavDir) $MasterFile)
        $upInputs += (Join-Path (Join-Path $DataRoot $FollowDir) 'members.jsonl')
        $upInputs += (Join-Path (Join-Path $DataRoot $WatchUpDir) 'updates.jsonl')
        $dDir = Join-Path $DataRoot $DynamicDir
        if (Test-Path -LiteralPath $dDir) { $upInputs += @(Get-ChildItem -LiteralPath $dDir -Filter '*.jsonl' -File | ForEach-Object { $_.FullName }) }
        $hDir = Join-Path $DataRoot $HistoryDir
        if (Test-Path -LiteralPath $hDir) { $upInputs += @(Get-ChildItem -LiteralPath $hDir -Filter '*.jsonl' -File | Where-Object { $_.Name -match '^\d{4}-\d{2}\.jsonl$' } | ForEach-Object { $_.FullName }) }
        $eDir = Join-Path $DataRoot $ExportDir
        if (Test-Path -LiteralPath $eDir) { $upInputs += @(Get-ChildItem -LiteralPath $eDir -Filter 'manifest.json' -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object { $_.FullName }) }
        foreach ($uf in $upInputs) { [void]$protected.Add([System.IO.Path]::GetFullPath([string]$uf)) }
    }
    foreach ($pf in $protected) {
        if ($outFull.Equals([string]$pf, $cmp)) {
            Write-Output ('ERROR: -OutFile would overwrite an input/config file: ' + $outFull); exit 2
        }
    }

    $outParent = [System.IO.Path]::GetDirectoryName($outFull)
    if ($outParent -and -not (Test-Path -LiteralPath $outParent)) { New-Item -ItemType Directory -Force -Path $outParent | Out-Null }
    # Atomic replace: write a sibling temp file first, then swap it in.
    $tmpOut = Join-Path $outParent ('.preset-' + [guid]::NewGuid().ToString('N') + '.tmp')
    $bytes = (New-Object System.Text.UTF8Encoding($false)).GetBytes($jsonText)
    try {
        [System.IO.File]::WriteAllBytes($tmpOut, $bytes)
        # [NullString]::Value is needed: a plain $null would bind to "" and
        # File.Replace rejects an empty backup file name.
        if ([System.IO.File]::Exists($outFull)) { [System.IO.File]::Replace($tmpOut, $outFull, [NullString]::Value) }
        else { [System.IO.File]::Move($tmpOut, $outFull) }
    } catch {
        try { if ([System.IO.File]::Exists($tmpOut)) { [System.IO.File]::Delete($tmpOut) } } catch { }
        throw
    }
}

if ($Table) {
    if ($Preset -eq 'fav-folder-audit') {
        $s = $envelope.summary
        Write-Output ("[fav-folder-audit] generatedAt=" + $envelope.generatedAt + " folders=" + $s.folders + " rawRows=" + $s.rawRows + " distinctBvid=" + $s.distinctBvid + " invalid=" + $s.invalid + " (timeKnown=" + $s.invalidTimeKnown + ", timeUnknown=" + $s.invalidTimeUnknown + ") memberships=" + $s.membershipTotal + " multiFolderRows=" + $s.multiFolderRows + " staleFolders=" + $s.staleFolders + " lowQualityProxy=" + $s.lowQualityProxy)
        foreach ($it in $envelope.items) {
            $line = "{0} | videos={1} invalid={2} ({3}%) timeUnknown={4} daysSinceFav={5} stale={6} lqProxy={7} actions={8}" -f $it.folder, $it.videos, $it.invalid, ([math]::Round($it.invalidRate * 100, 1)), $it.invalidTimeUnknown, $it.daysSinceLatestFav, $it.stale, $it.lowQualityProxy, (@($it.suggestedActions) -join ',')
            Write-Output $line
        }
    }
    elseif ($Preset -eq 'weekly-topics') {
        $s = $envelope.summary
        Write-Output ("[weekly-topics] window " + $envelope.window.from + " .. " + $envelope.window.to + " (exclusive) rawRows=" + $s.rawRows + " afterDedup=" + $s.afterDedup + " partitions=" + $s.distinctPartitions + " untaggedShare=" + $s.untaggedShare + " completionCoverage=" + $s.completionCoverage)
        $rank = 0
        foreach ($it in $envelope.items) {
            $rank++
            $kws = @($it.keywords | ForEach-Object { $_.term }) -join ','
            $ex = ''
            if (@($it.examples).Count -gt 0) { $ex = [string]$it.examples[0].title; if ($ex.Length -gt 30) { $ex = $ex.Substring(0, 30) + '...' } }
            Write-Output ("#{0} {1} | videos={2} rows={3} share={4} prev={5} trend={6} avgCompletion={7} | kw: {8} | top: {9}" -f $rank, $it.tag, $it.videos, $it.rawRows, $it.share, $it.prevVideos, $it.trend, $it.avgCompletion, $kws, $ex)
        }
    }
    elseif ($Preset -eq 'collection-audit') {
        $s = $envelope.summary
        Write-Output ("[collection-audit] generatedAt=" + $envelope.generatedAt + " total=" + $s.total + " ugcSeasons=" + $s.ugcSeasons + " folders=" + $s.folders + " otherTypes=" + $s.otherTypes + " invalid=" + $s.invalid + " dormant=" + $s.dormant + " empty=" + $s.empty + " mediaTotal=" + $s.mediaTotal + " detailsAvailable=" + $s.detailsAvailable + " detailsMissing=" + $s.detailsMissingAmongUgcSeasons + " staleDays=" + $s.staleDays)
        $rank = 0
        foreach ($it in $envelope.items) {
            $rank++
            if ($rank -gt $Top) { break }
            Write-Output ("#{0} id={1} [{2}] media={3} fetched={4} invalid={5} dormant={6} daysSinceUpdate={7} actions=[{8}] | {9} | up={10}" -f $rank, $it.id, $it.typeLabel, $it.mediaCount, [string]$it.mediaFetched, $it.invalid, $it.dormant, [string]$it.daysSinceUpdate, (@($it.suggestedActions) -join ','), $it.title, $it.upper.name)
        }
    }
    elseif ($Preset -eq 'delayed-revisit') {
        $s = $envelope.summary
        Write-Output ("[delayed-revisit] generatedAt=" + $envelope.generatedAt + " total=" + $s.total + " pending=" + $s.pending + " due=" + $s.due + " scheduled=" + $s.scheduled + " done=" + $s.done + " failed=" + $s.failed + " reportsReady=" + $s.reportsReady + " withNew=" + $s.reportsWithNewComments + " dueBvids=" + (@($s.dueBvids) -join ','))
        $rank = 0
        foreach ($it in $envelope.items) {
            $rank++
            if ($rank -gt $Top) { break }
            Write-Output ("#{0} {1} [{2}] due={3} daysUntilDue={4} actions=[{5}] | {6}" -f $rank, $it.bvid, $it.status, $it.dueAt, [string]$it.daysUntilDue, (@($it.suggestedActions) -join ','), $it.title)
            if ($it.note) { Write-Output ("    note: " + $it.note) }
            $d = $it.latest
            if ($d) {
                Write-Output ("    new=" + $d.newCount + " window=" + $d.baselineCount + "->" + $d.currentCount + " missingFromWindow=" + $d.missingFromWindowCount + " partialWindow=" + $d.partialWindow + " kwAdded=" + @($d.keywords.added).Count + " kwRemoved=" + @($d.keywords.removed).Count + " movers=" + @($d.keywords.movers).Count)
                foreach ($h in @($d.topNewComments)) {
                    $m = [string]$h.msg; $m = ($m -replace '\s+', ' '); if ($m.Length -gt 60) { $m = $m.Substring(0, 60) + '...' }
                    Write-Output ("    top: " + [string]$h.like + " likes | " + [string]$h.uname + ": " + $m)
                }
                if (@($d.keywords.added).Count -gt 0) { Write-Output ("    kw+ " + ((@($d.keywords.added) | ForEach-Object { $_.term + '(' + $_.count + ')' }) -join ', ')) }
                if (@($d.keywords.removed).Count -gt 0) { Write-Output ("    kw- " + ((@($d.keywords.removed) | ForEach-Object { $_.term + '(' + $_.count + ')' }) -join ', ')) }
                if (@($d.keywords.movers).Count -gt 0) { Write-Output ("    kw~ " + ((@($d.keywords.movers) | ForEach-Object { $_.term + '(' + $_.before + '->' + $_.after + ')' }) -join ', ')) }
                $sd = @($d.statsDelta | Where-Object { $null -ne $_.delta } | ForEach-Object { $_.field + ':' + [string]$_.before + '->' + [string]$_.after + ' (' + [string]$_.delta + ')' }) -join ' '
                if ($sd) { Write-Output ("    stats " + $sd) }
            }
            if ($it.lastError) { Write-Output ("    error: " + $it.lastError) }
        }
    }
    elseif ($Preset -eq 'special-follow-seat') {
        $s = $envelope.summary
        Write-Output ("[special-follow-seat] generatedAt=" + $envelope.generatedAt + " seats=" + $s.seats + " observed=" + $s.observedSeats + " unobserved=" + $s.unobservedSeats + " active=" + $s.activeSeats + " idle=" + $s.idleSeats + " missing=" + $s.missingSeats + " observedEmpty=" + $s.observedEmptySeats + " failedCheck=" + $s.failedCheckSeats + " vacateCandidates=" + $s.vacateCandidates + " idleDays=" + $s.idleDays + " missingDays=" + $s.missingDays + " candidatesActive=" + $s.candidatesActive)
        $rank = 0
        foreach ($it in $envelope.items) {
            $rank++
            if ($rank -gt $Top) { break }
            $ttl = [string]$it.lastDynamicTitle
            if ($ttl.Length -gt 40) { $ttl = $ttl.Substring(0, 40) + '...' }
            Write-Output ("#{0} {1} ({2}) state={3} daysSinceLastDynamic={4} last={5} actions=[{6}] | {7}" -f $rank, $it.uname, $it.mid, $it.dynamicState, [string]$it.daysSinceLastDynamic, [string]$it.lastDynamicAt, (@($it.suggestedActions) -join ','), $ttl)
        }
    }
    else {
        # up-profile
        $s = $envelope.summary
        $grpText = @($s.groups) -join ','
        Write-Output ("[up-profile] mid=" + [string]$s.mid + " name=" + $s.name + " followed=" + $s.followed + " special=" + $s.isSpecial + " groups=[" + $grpText + "] watchRows=" + [string]$s.watchRows + " watchVideos=" + [string]$s.watchVideos + " avgCompletion=" + [string]$s.avgCompletion + " favRows=" + [string]$s.favRows + " favVideos=" + [string]$s.favVideos + " dynamics=" + [string]$s.dynamicsCount + " posts=" + [string]$s.postsCount + " articlesSaved=" + [string]$s.articlesSaved)
        $it = $envelope.items[0]
        if ($null -ne $it.watch) {
            $parts = @($it.watch.partitions | ForEach-Object { $_.tag + ':' + $_.videos }) -join ', '
            Write-Output ("  watch: rows=" + $it.watch.rows + " videos=" + $it.watch.videos + " completionRows=" + $it.watch.completionRows + " derived=" + $it.watch.derivedCompletionRows + " first=" + [string]$it.watch.firstViewAt + " last=" + [string]$it.watch.lastViewAt + " partitions(" + $it.watch.partitionsTotal + "): " + $parts)
        }
        if ($null -ne $it.posts) { Write-Output ("  posts: tracked=" + $it.posts.tracked + " count=" + [string]$it.posts.count + " last=" + [string]$it.posts.lastPostAt) }
        if ($null -ne $it.dynamics) { Write-Output ("  dynamics: observed=" + $it.dynamics.observed + " count=" + [string]$it.dynamics.count + " last=" + [string]$it.dynamics.lastDynamicAt) }
        if ($null -ne $it.articles) { Write-Output ("  articles: archived=" + $it.articles.archived + " saved=" + [string]$it.articles.saved + " failed=" + [string]$it.articles.failed) }
        if (@($envelope.missing).Count -gt 0) { Write-Output ("  missing: " + ((@($envelope.missing) | ForEach-Object { $_.field }) -join ', ')) }
    }
}
else {
    Write-Output $jsonText
}
