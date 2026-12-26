#requires -version 5.1
<#
  doctor.ps1 - read-only health check for the local archive.

  Answers "is my archive still sound, and when did I last back it up?" without
  touching the network. Nothing is written: the script only reads jsonl, json
  and directory listings.

  Checks:
    config        config.json parses, DataRoot exists, expected dirs exist
    history       month files parse; required fields; exact duplicates;
                  rows filed under the wrong month; freshness
    watch-later   stored next to history but with a different schema
    favorites     master table parses; duplicate bvid; invalid/attr agreement
    covers        cover files on disk vs favourites that still need one
    details       per-video details parse; duplicates; orphans; coverage
    heat          counter snapshots parse; duplicate bvid+date; orphans
    state         state.json / last-result.json agree with the data
    backup        newest archive per target, age, mirror parity
    disk          free space on the data and backup volumes
    logs          collection log coverage for the last few days

  Output: one line per check, then a summary. -Json emits a machine-readable
  report instead (schema 1). Exit codes: 0 no errors, 1 one or more errors,
  2 config.json missing or DataRoot not found.

  NOTE: pure ASCII on purpose. Windows PowerShell 5.1 decodes BOM-less .ps1 as
  GBK; one non-ASCII byte here would break parsing. Directory names come from
  config.json, so data paths may still be Chinese.
#>
[CmdletBinding()]
param(
    [string]$DataDir = '',
    [switch]$Json,
    [switch]$SkipBackup,
    [int]$StaleDays = 3,
    [int]$BackupMaxDays = 7,
    [int]$BackupErrorDays = 30
)

$ErrorActionPreference = 'Stop'
# --- encoding bootstrap -------------------------------------------------------
# A child PowerShell writes its output as UTF-8 while the parent decodes with
# the ANSI code page, which is how "access denied" turns into mojibake in an
# error dialog. Both sides agreeing on UTF-8 avoids that.
try {
    $script:OutEncoding = New-Object System.Text.UTF8Encoding($false)
    [Console]::OutputEncoding = $script:OutEncoding
    $OutputEncoding = $script:OutEncoding
} catch { }
# -----------------------------------------------------------------------------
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
$script:Quiet = [bool]$Json
$script:Results = New-Object System.Collections.ArrayList
$script:Counts = [ordered]@{}
$script:Clock = [System.Diagnostics.Stopwatch]::StartNew()

function Add-Result {
    param(
        [string]$Id,
        [ValidateSet('OK', 'INFO', 'WARN', 'ERROR')][string]$Status,
        [string]$Message,
        $Detail = @{}
    )
    [void]$script:Results.Add([pscustomobject]@{
        id      = $Id
        status  = $Status
        message = $Message
        detail  = $Detail
    })
    if (-not $script:Quiet) {
        $color = 'Gray'
        if ($Status -eq 'OK') { $color = 'Green' }
        elseif ($Status -eq 'WARN') { $color = 'Yellow' }
        elseif ($Status -eq 'ERROR') { $color = 'Red' }
        $tag = '[' + $Status + ']'
        Write-Host ($tag.PadRight(8) + $Id.PadRight(16) + ' ') -NoNewline -ForegroundColor $color
        Write-Host $Message
    }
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

function Test-Has {
    param($Obj, [string]$Name)
    return [bool]($Obj -and $Obj.PSObject.Properties[$Name])
}

function Read-LinesShared {
    # A collection run may be replacing the master table while doctor reads it,
    # so share the handle instead of taking an exclusive-share read lock.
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

function Get-AgeDays {
    param([datetime]$When)
    return [math]::Round(((Get-Date) - $When).TotalDays, 2)
}

function Get-UnixAgeDays {
    param([int64]$Unix)
    if ($Unix -le 0) { return [double]::MaxValue }
    $then = [DateTimeOffset]::FromUnixTimeSeconds($Unix).ToLocalTime()
    return [math]::Round(([DateTimeOffset]::Now - $then).TotalDays, 2)
}

function Get-FreeGb {
    param([string]$Path)
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        $root = [System.IO.Path]::GetPathRoot($full)
        if (-not $root) { return $null }
        $d = New-Object System.IO.DriveInfo($root)
        if (-not $d.IsReady) { return $null }
        return [math]::Round($d.AvailableFreeSpace / 1GB, 1)
    } catch { return $null }
}

function Format-Num {
    param($Value)
    return ('{0:N0}' -f [int64]$Value)
}

# ------------------------------------------------------------------ config ---

$cfgFile = Join-Path $Root 'config.json'
if (-not (Test-Path $cfgFile)) {
    Write-Host 'ERROR: config.json not found; run setup.ps1 first.' -ForegroundColor Red
    exit 2
}
$Cfg = $null
try {
    $Cfg = [System.IO.File]::ReadAllText($cfgFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
} catch {
    Write-Host ('ERROR: config.json does not parse: ' + $_.Exception.Message) -ForegroundColor Red
    exit 2
}
if (-not $script:Quiet) {
    Write-Host ''
    Write-Host 'B-Impression archive doctor' -ForegroundColor Cyan
}
Add-Result 'config' 'OK' 'config.json parses'

$DataRoot = $DataDir
if (-not $DataRoot) { $DataRoot = [string]$Cfg.DataRoot }
if (-not $DataRoot -or -not (Test-Path $DataRoot)) {
    Add-Result 'datapath' 'ERROR' ('DataRoot not found: ' + $DataRoot)
    if ($script:Quiet) {
        [pscustomobject]@{
            schema = 1; generated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            dataRoot = $DataRoot; error = 'DataRoot not found'
        } | ConvertTo-Json -Depth 4
    }
    exit 2
}
$DataRoot = (Resolve-Path $DataRoot).Path
$script:Counts['dataRoot'] = $DataRoot
if (-not $script:Quiet) { Write-Host ('DataRoot: ' + $DataRoot) -ForegroundColor DarkGray }

$DirHistory = Join-Path $DataRoot (Get-DirName $Cfg 'History' 'history')
$DirFav     = Join-Path $DataRoot (Get-DirName $Cfg 'Fav' 'favorites')
$DirDetail  = Join-Path $DataRoot (Get-DirName $Cfg 'Detail' 'details')
$DirHeat    = Join-Path $DataRoot (Get-DirName $Cfg 'Heat' 'heat')
$DirCover   = Join-Path $DataRoot (Get-DirName $Cfg 'Cover' 'covers')
$DirLog     = Join-Path $DataRoot (Get-DirName $Cfg 'Log' 'logs')
$MasterFile = Get-Text $Cfg 'masterFile' 'favorites-master.jsonl'
$LaterFile  = Get-Text $Cfg 'watchLaterFile' 'watch-later.jsonl'

$requiredDirs = @($DirHistory, $DirFav)
$missingDirs = @($requiredDirs | Where-Object { -not (Test-Path $_) })
if ($missingDirs.Count -gt 0) {
    Add-Result 'dirs' 'ERROR' ('required data directories missing: ' + ($missingDirs -join '; '))
}
else {
    $optionalMissing = @(@($DirDetail, $DirHeat, $DirCover, $DirLog) | Where-Object { -not (Test-Path $_) })
    if ($optionalMissing.Count -gt 0) {
        Add-Result 'dirs' 'WARN' ('optional directories missing: ' + ($optionalMissing -join '; '))
    }
    else {
        Add-Result 'dirs' 'OK' 'history / favorites / details / heat / covers / logs present'
    }
}

# ---------------------------------------------------------------- history ---

$historyRows = 0
$historyBad = 0
$historyBadField = 0
$historyDup = 0
$historyMonthMismatch = 0
$historyMax = [int64]0
$historyMin = [int64]0
$historyMonths = New-Object System.Collections.ArrayList
$historyBvids = @{}
$historyAids = @{}

$monthFiles = @()
if (Test-Path $DirHistory) {
    $monthFiles = @(Get-ChildItem $DirHistory -Filter '*.jsonl' -File |
                    Where-Object { $_.Name -match '^[0-9]{4}-[0-9]{2}\.jsonl$' } |
                    Sort-Object Name)
}

if ($monthFiles.Count -eq 0) {
    Add-Result 'history' 'ERROR' 'no YYYY-MM.jsonl history files found'
}
else {
    $seenKeys = @{}
    $badSamples = New-Object System.Collections.ArrayList
    foreach ($mf in $monthFiles) {
        [void]$historyMonths.Add($mf.BaseName)
        $fileMonth = $mf.BaseName
        $lineNo = 0
        foreach ($line in [System.IO.File]::ReadLines($mf.FullName)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $lineNo++
            $row = $null
            try { $row = $line | ConvertFrom-Json }
            catch {
                $historyBad++
                if ($badSamples.Count -lt 3) { [void]$badSamples.Add($mf.Name + ':' + $lineNo) }
                continue
            }
            $historyRows++

            $ok = $true
            if (-not (Test-Has $row 'view_at') -or $null -eq $row.view_at) { $ok = $false }
            if (-not (Test-Has $row 'title') -or [string]::IsNullOrWhiteSpace([string]$row.title)) { $ok = $false }
            if (-not (Test-Has $row 'duration') -or $null -eq $row.duration) { $ok = $false }
            $bvid = ''
            $aid = [int64]0
            if (Test-Has $row 'bvid') { $bvid = [string]$row.bvid }
            if (Test-Has $row 'aid' -and $null -ne $row.aid) {
                try { $aid = [int64]$row.aid } catch { $ok = $false }
            }
            if ($bvid -eq '' -and $aid -le 0) { $ok = $false }
            if (-not $ok) { $historyBadField++ }

            $t = [int64]0
            if ($null -ne $row.view_at) {
                try { $t = [int64]$row.view_at } catch { $t = 0 }
            }
            if ($t -le 0) { $historyBadField++ }
            else {
                if ($historyMin -eq 0 -or $t -lt $historyMin) { $historyMin = $t }
                if ($t -gt $historyMax) { $historyMax = $t }
                $realMonth = [DateTimeOffset]::FromUnixTimeSeconds($t).ToLocalTime().ToString('yyyy-MM')
                if ($realMonth -ne $fileMonth) { $historyMonthMismatch++ }
            }
            if ($bvid -ne '') { $historyBvids[$bvid] = 1 }
            if ($aid -gt 0) { $historyAids[[string]$aid] = 1 }

            $key = [string]$t + '|' + $bvid + '|' + [string]$aid
            if ($seenKeys.ContainsKey($key)) { $historyDup++ } else { $seenKeys[$key] = 1 }
        }
    }

    $script:Counts['historyFiles'] = $monthFiles.Count
    $script:Counts['historyRows'] = $historyRows
    $script:Counts['historyBadLines'] = $historyBad
    $script:Counts['historyBadFields'] = $historyBadField
    $script:Counts['historyDuplicates'] = $historyDup
    $script:Counts['historyMonthMismatch'] = $historyMonthMismatch

    if ($historyBad -gt 0) {
        Add-Result 'history.parse' 'ERROR' ((Format-Num $historyBad) + ' line(s) are not valid JSON') @{ samples = @($badSamples) }
    } else {
        Add-Result 'history.parse' 'OK' ((Format-Num $historyRows) + ' rows in ' + $monthFiles.Count + ' month file(s)')
    }

    if ($historyBadField -gt 0) {
        Add-Result 'history.fields' 'WARN' ((Format-Num $historyBadField) + ' row(s) miss view_at/title/duration or a usable id')
    } else {
        Add-Result 'history.fields' 'OK' 'view_at, title, duration and id present on every row'
    }

    if ($historyDup -gt 0) {
        Add-Result 'history.dupes' 'WARN' ((Format-Num $historyDup) + ' exact duplicate row(s) (same view_at + id)')
    } else {
        Add-Result 'history.dupes' 'OK' 'no exact duplicate rows'
    }

    if ($historyMonthMismatch -gt 0) {
        Add-Result 'history.months' 'WARN' ((Format-Num $historyMonthMismatch) + ' row(s) filed under the wrong month')
    } elseif ($historyMin -gt 0) {
        $first = [DateTimeOffset]::FromUnixTimeSeconds($historyMin).ToLocalTime().ToString('yyyy-MM-dd')
        $last = [DateTimeOffset]::FromUnixTimeSeconds($historyMax).ToLocalTime().ToString('yyyy-MM-dd')
        Add-Result 'history.months' 'OK' ('months ' + ($historyMonths -join ', ') + '; ' + $first + ' .. ' + $last)
    }

    $histAge = Get-UnixAgeDays $historyMax
    $script:Counts['historyNewestAgeDays'] = $histAge
    if ($histAge -gt $StaleDays) {
        Add-Result 'history.fresh' 'WARN' ('newest view is ' + $histAge + ' day(s) old; scheduled collection may have stopped')
    } else {
        Add-Result 'history.fresh' 'OK' ('newest view ' + $histAge + ' day(s) old')
    }
}

# ------------------------------------------------------------ watch later ---

$laterPath = Join-Path $DirHistory $LaterFile
if (Test-Path $laterPath) {
    $laterRows = 0
    $laterBad = 0
    $laterHasViewAt = $false
    foreach ($line in [System.IO.File]::ReadLines($laterPath)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $laterRows++
        $row = $null
        try { $row = $line | ConvertFrom-Json } catch { $laterBad++; continue }
        if (Test-Has $row 'view_at') { $laterHasViewAt = $true }
    }
    $script:Counts['watchLaterRows'] = $laterRows
    if ($laterBad -gt 0) {
        Add-Result 'watchlater' 'WARN' ((Format-Num $laterBad) + ' invalid line(s) in ' + $LaterFile)
    } elseif ($laterHasViewAt) {
        Add-Result 'watchlater' 'WARN' ($LaterFile + ' carries a view_at field; keep it out of history statistics')
    } else {
        Add-Result 'watchlater' 'OK' ((Format-Num $laterRows) + ' rows, separate schema as expected')
    }
} else {
    Add-Result 'watchlater' 'INFO' ($LaterFile + ' not present')
}

# -------------------------------------------------------------- favorites ---

$favRows = 0
$favBad = 0
$favDup = 0
$favBadField = 0
$favInvalid = 0
$favAttrInvalid = 0
$favInvalidNoSince = 0
$favNoFolder = 0
$favBvids = @{}
$favFolders = @{}
$favValidCount = 0

if (Test-Path $DirFav) {
    $masterPath = Join-Path $DirFav $MasterFile
    if (Test-Path $masterPath) {
        $favSeen = @{}
        foreach ($line in (Read-LinesShared $masterPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $row = $null
            try { $row = $line | ConvertFrom-Json } catch { $favBad++; continue }
            $favRows++

            $bvid = ''
            if (Test-Has $row 'bvid') { $bvid = [string]$row.bvid }
            $aid = [int64]0
            if (Test-Has $row 'aid' -and $null -ne $row.aid) {
                try { $aid = [int64]$row.aid } catch { }
            }
            $folder = ''
            if (Test-Has $row 'folder') { $folder = [string]$row.folder }
            $title = ''
            if (Test-Has $row 'title') { $title = [string]$row.title }
            $favTime = [int64]0
            if (Test-Has $row 'fav_time' -and $null -ne $row.fav_time) {
                try { $favTime = [int64]$row.fav_time } catch { }
            }

            if (($bvid -eq '' -and $aid -le 0) -or [string]::IsNullOrWhiteSpace($title)) { $favBadField++ }
            if ($favTime -le 0) { $favBadField++ }
            if ([string]::IsNullOrWhiteSpace($folder)) { $favNoFolder++ } else { $favFolders[$folder] = 1 }

            $isInvalid = $false
            if (Test-Has $row 'invalid') { $isInvalid = [bool]$row.invalid }
            if ($isInvalid) {
                $favInvalid++
                if (-not (Test-Has $row 'invalid_since') -or [string]::IsNullOrWhiteSpace([string]$row.invalid_since)) {
                    $favInvalidNoSince++
                }
            } else {
                $favValidCount++
            }
            $attr = 0
            if (Test-Has $row 'attr' -and $null -ne $row.attr) {
                try { $attr = [int]$row.attr } catch { $attr = 0 }
            }
            if (($attr -band 1) -ne 0) { $favAttrInvalid++ }

            if ($bvid -ne '') {
                if ($favSeen.ContainsKey($bvid)) { $favDup++ } else { $favSeen[$bvid] = 1 }
                $favBvids[$bvid] = 1
            }
        }

        $script:Counts['favRows'] = $favRows
        $script:Counts['favBadLines'] = $favBad
        $script:Counts['favDuplicates'] = $favDup
        $script:Counts['favBadFields'] = $favBadField
        $script:Counts['favInvalid'] = $favInvalid
        $script:Counts['favValid'] = $favValidCount
        $script:Counts['favFolders'] = $favFolders.Count

        if ($favBad -gt 0) {
            Add-Result 'fav.parse' 'ERROR' ((Format-Num $favBad) + ' line(s) are not valid JSON')
        } else {
            Add-Result 'fav.parse' 'OK' ((Format-Num $favRows) + ' rows, ' + $favFolders.Count + ' folder(s)')
        }

        if ($favDup -gt 0) {
            Add-Result 'fav.dupes' 'ERROR' ((Format-Num $favDup) + ' duplicate bvid(s); the master table must be unique')
        } else {
            Add-Result 'fav.dupes' 'OK' 'bvid unique across the master table'
        }

        if ($favBadField -gt 0 -or $favNoFolder -gt 0) {
            Add-Result 'fav.fields' 'WARN' ((Format-Num $favBadField) + ' incomplete row(s), ' + (Format-Num $favNoFolder) + ' without a folder')
        } else {
            Add-Result 'fav.fields' 'OK' 'title / fav_time / folder present on every row'
        }

        $attrDiff = [math]::Abs($favInvalid - $favAttrInvalid)
        if ($attrDiff -gt 0) {
            Add-Result 'fav.invalid' 'WARN' ('invalid flag and attr bit 1 disagree on ' + (Format-Num $attrDiff) + ' row(s)')
        } elseif ($favInvalidNoSince -gt 0) {
            Add-Result 'fav.invalid' 'WARN' ((Format-Num $favInvalidNoSince) + ' invalid row(s) have no invalid_since')
        } else {
            Add-Result 'fav.invalid' 'OK' ((Format-Num $favInvalid) + ' invalid of ' + (Format-Num $favRows) + '; attr bit agrees')
        }
    } else {
        Add-Result 'fav.parse' 'ERROR' ('master table missing: ' + $masterPath)
    }
} else {
    Add-Result 'fav.parse' 'ERROR' 'favorites directory missing'
}

# ------------------------------------------------------------------ covers ---

$coverFiles = 0
$coverOrphans = 0
$coverExt = @{}
if (Test-Path $DirCover) {
    $allCovers = @(Get-ChildItem $DirCover -Recurse -File -ErrorAction SilentlyContinue)
    $coverFiles = $allCovers.Count
    foreach ($cf in $allCovers) {
        $ext = $cf.Extension.ToLowerInvariant()
        if (-not $coverExt.ContainsKey($ext)) { $coverExt[$ext] = 0 }
        $coverExt[$ext]++
        if ($favBvids.Count -gt 0) {
            $stem = [System.IO.Path]::GetFileNameWithoutExtension($cf.Name)
            if (-not $favBvids.ContainsKey($stem)) { $coverOrphans++ }
        }
    }
    $script:Counts['coverFiles'] = $coverFiles
    $script:Counts['coverOrphans'] = $coverOrphans
    $missingCovers = [math]::Max(0, $favValidCount - $coverFiles)
    $script:Counts['coverMissing'] = $missingCovers
    if ($coverOrphans -gt 0) {
        Add-Result 'covers' 'WARN' ((Format-Num $coverFiles) + ' file(s), ' + (Format-Num $coverOrphans) + ' not matching any favourite')
    } elseif ($missingCovers -gt 0) {
        Add-Result 'covers' 'WARN' ((Format-Num $coverFiles) + ' file(s); ' + (Format-Num $missingCovers) + ' valid favourite(s) have no cover yet')
    } else {
        Add-Result 'covers' 'OK' ((Format-Num $coverFiles) + ' file(s), ' + (Format-Num $favValidCount) + ' valid favourite(s) covered')
    }
} else {
    Add-Result 'covers' 'INFO' 'cover directory not present'
}

# ----------------------------------------------------------------- details ---

if (Test-Path $DirDetail) {
    $detailPath = Join-Path $DirDetail 'details.jsonl'
    if (Test-Path $detailPath) {
        $detailRows = 0
        $detailBad = 0
        $detailDup = 0
        $detailOrphan = 0
        $detailSeen = @{}
        foreach ($line in [System.IO.File]::ReadLines($detailPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $row = $null
            try { $row = $line | ConvertFrom-Json } catch { $detailBad++; continue }
            $detailRows++
            $bvid = ''
            if (Test-Has $row 'bvid') { $bvid = [string]$row.bvid }
            if ($bvid -eq '') { $detailBad++; continue }
            if ($detailSeen.ContainsKey($bvid)) { $detailDup++ } else { $detailSeen[$bvid] = 1 }
            if (-not $favBvids.ContainsKey($bvid) -and -not $historyBvids.ContainsKey($bvid)) { $detailOrphan++ }
        }
        $script:Counts['detailRows'] = $detailRows
        $script:Counts['detailBadLines'] = $detailBad
        $script:Counts['detailDuplicates'] = $detailDup
        $script:Counts['detailOrphans'] = $detailOrphan
        $coverage = 0
        if ($favRows -gt 0) { $coverage = [math]::Round(100.0 * $detailRows / $favRows, 1) }
        $script:Counts['detailCoveragePct'] = $coverage

        if ($detailBad -gt 0) {
            Add-Result 'details.parse' 'ERROR' ((Format-Num $detailBad) + ' invalid line(s)')
        } elseif ($detailDup -gt 0) {
            Add-Result 'details.parse' 'WARN' ((Format-Num $detailDup) + ' duplicate bvid(s)')
        } else {
            Add-Result 'details.parse' 'OK' ((Format-Num $detailRows) + ' rows, ' + $coverage + '% of favourites')
        }
        if ($detailOrphan -gt 0) {
            Add-Result 'details.orphans' 'INFO' ((Format-Num $detailOrphan) + ' detail(s) no longer in history or favourites (safe to keep)')
        } else {
            Add-Result 'details.orphans' 'OK' 'every detail row still points at a known video'
        }
    } else {
        Add-Result 'details.parse' 'INFO' 'details.jsonl not present'
    }
} else {
    Add-Result 'details.parse' 'INFO' 'detail directory not present'
}

# -------------------------------------------------------------------- heat ---

if (Test-Path $DirHeat) {
    $heatPath = Join-Path $DirHeat 'stats.jsonl'
    if (Test-Path $heatPath) {
        $heatRows = 0
        $heatBad = 0
        $heatDup = 0
        $heatOrphan = 0
        $heatDates = @{}
        $heatSeen = @{}
        foreach ($line in [System.IO.File]::ReadLines($heatPath)) {
            if ([string]::IsNullOrWhiteSpace($line)) { continue }
            $row = $null
            try { $row = $line | ConvertFrom-Json } catch { $heatBad++; continue }
            $heatRows++
            $bvid = ''
            $date = ''
            if (Test-Has $row 'bvid') { $bvid = [string]$row.bvid }
            if (Test-Has $row 'date') { $date = [string]$row.date }
            if ($bvid -eq '' -or $date -notmatch '^[0-9]{4}-[0-9]{2}-[0-9]{2}$') { $heatBad++; continue }
            $key = $bvid + '|' + $date
            if ($heatSeen.ContainsKey($key)) { $heatDup++ } else { $heatSeen[$key] = 1 }
            $heatDates[$date] = 1
            if (-not $favBvids.ContainsKey($bvid)) { $heatOrphan++ }
        }
        $script:Counts['heatRows'] = $heatRows
        $script:Counts['heatBadLines'] = $heatBad
        $script:Counts['heatDuplicates'] = $heatDup
        $script:Counts['heatOrphans'] = $heatOrphan
        $script:Counts['heatDates'] = $heatDates.Count

        if ($heatBad -gt 0) {
            Add-Result 'heat.parse' 'ERROR' ((Format-Num $heatBad) + ' invalid line(s)')
        } elseif ($heatDup -gt 0) {
            Add-Result 'heat.dupes' 'WARN' ((Format-Num $heatDup) + ' duplicate bvid+date key(s)')
        } else {
            Add-Result 'heat.parse' 'OK' ((Format-Num $heatRows) + ' rows over ' + $heatDates.Count + ' day(s)')
        }
        if ($heatOrphan -gt 0) {
            Add-Result 'heat.orphans' 'WARN' ((Format-Num $heatOrphan) + ' row(s) reference a video outside favourites')
        } else {
            Add-Result 'heat.orphans' 'OK' 'every heat row maps to a favourite'
        }
        $sortedDates = @($heatDates.Keys | Sort-Object)
        $newestHeat = ''
        if ($sortedDates.Count -gt 0) { $newestHeat = [string]$sortedDates[$sortedDates.Count - 1] }
        if ($newestHeat) {
            $heatAge = [math]::Round(((Get-Date).Date - ([datetime]::ParseExact($newestHeat, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture)).Date).TotalDays, 0)
            if ($heatAge -gt $StaleDays) {
                Add-Result 'heat.fresh' 'INFO' ('newest snapshot ' + $heatAge + ' day(s) old (opt-in sampling)')
            } else {
                Add-Result 'heat.fresh' 'OK' ('newest snapshot ' + $heatAge + ' day(s) old')
            }
        }
    } else {
        Add-Result 'heat.parse' 'INFO' 'stats.jsonl not present'
    }
} else {
    Add-Result 'heat.parse' 'INFO' 'heat directory not present'
}

# ----------------------------------------------------------- state / result ---

$maxHistory = $historyMax
$statePath = Join-Path $DirHistory 'state.json'
if (Test-Path $statePath) {
    $state = $null
    try { $state = [System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
    if (-not $state) {
        Add-Result 'state' 'WARN' 'state.json does not parse'
    } else {
        $cursor = [int64]0
        if (Test-Has $state 'lastViewAt') { try { $cursor = [int64]$state.lastViewAt } catch { } }
        if ($cursor -gt 0 -and $maxHistory -gt 0 -and $cursor -gt $maxHistory) {
            Add-Result 'state' 'WARN' ('cursor is ahead of the newest stored view by ' + ($cursor - $maxHistory) + 's')
        } elseif ($cursor -gt 0 -and $maxHistory -gt 0 -and ($maxHistory - $cursor) -gt 86400) {
            Add-Result 'state' 'WARN' ('cursor lags the newest stored view by more than a day')
        } else {
            Add-Result 'state' 'OK' 'incremental cursor agrees with the stored data'
        }
    }
}

# last-result.json is only written when a collection succeeds, so an expired
# login or a CDP failure left it looking healthy. status.json is written by
# run-task.ps1 on every run (ok / fail / running); read it before last-result.
$statusPath = Join-Path $PSScriptRoot 'status.json'
$lastState = ''
$lastMode = ''
$lastRunExit = $null
$lastRunEnd = ''
if (Test-Path $statusPath) {
    $st = $null
    try { $st = [System.IO.File]::ReadAllText($statusPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
    if ($st) {
        if (Test-Has $st 'state') { $lastState = [string]$st.state }
        if (Test-Has $st 'mode') { $lastMode = [string]$st.mode }
        if (Test-Has $st 'exit') { $lastRunExit = $st.exit }
        if (Test-Has $st 'ended') { $lastRunEnd = [string]$st.ended }
    }
}

$resultPath = Join-Path $DataRoot 'last-result.json'
if ($lastState -eq 'fail') {
    $exitText = '?'
    if ($null -ne $lastRunExit) { $exitText = [string][int]$lastRunExit }
    $script:Counts['lastRunExit'] = $lastRunExit
    Add-Result 'lastrun' 'WARN' ('last run FAILED (mode=' + $lastMode + ', exit=' + $exitText + ')')
} elseif ($lastState -eq 'running') {
    Add-Result 'lastrun' 'INFO' ('run in progress (mode=' + $lastMode + ')')
} elseif ($lastState -eq 'ok' -and $lastRunEnd) {
    $runAge = [double]::MaxValue
    try { $runAge = [math]::Round(((Get-Date) - ([datetime]$lastRunEnd)).TotalDays, 2) } catch { }
    $script:Counts['lastRunExit'] = 0
    $script:Counts['lastRunAgeDays'] = $runAge
    if ($runAge -gt $StaleDays) {
        Add-Result 'lastrun' 'WARN' ('last run (' + $lastMode + ') finished ' + $runAge + ' day(s) ago')
    } else {
        Add-Result 'lastrun' 'OK' ('last run (' + $lastMode + ') exit 0, ' + $runAge + ' day(s) ago')
    }
} elseif (Test-Path $resultPath) {
    $last = $null
    try { $last = [System.IO.File]::ReadAllText($resultPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
    if (-not $last) {
        Add-Result 'lastrun' 'WARN' 'last-result.json does not parse'
    } else {
        $exit = 0
        if (Test-Has $last 'exit') { try { $exit = [int]$last.exit } catch { } }
        $fin = ''
        if (Test-Has $last 'finished') { $fin = [string]$last.finished }
        $finAge = [double]::MaxValue
        if ($fin) {
            try { $finAge = [math]::Round(((Get-Date) - ([datetime]$fin)).TotalDays, 2) } catch { }
        }
        $script:Counts['lastRunExit'] = $exit
        $script:Counts['lastRunAgeDays'] = $finAge
        if ($exit -ne 0) {
            Add-Result 'lastrun' 'WARN' ('last collection exited ' + $exit + ' (' + $fin + ')')
        } elseif ($finAge -gt $StaleDays) {
            Add-Result 'lastrun' 'WARN' ('last collection finished ' + $finAge + ' day(s) ago')
        } else {
            Add-Result 'lastrun' 'OK' ('last collection exit 0, ' + $finAge + ' day(s) ago')
        }
    }
}

# ------------------------------------------------------------------ backup ---

if (-not $SkipBackup) {
    $targets = @()
    if ($Cfg.BackupTargets) {
        foreach ($t in @($Cfg.BackupTargets)) {
            $tp = if ($t -is [string]) { $t } elseif ($t.Path) { [string]$t.Path } else { '' }
            if ($tp) { $targets += $tp }
        }
    }
    if ($targets.Count -eq 0) {
        $cold = [string]$Cfg.ColdBackup
        $one = Join-Path ([string]$Cfg.OneDrive) ([string]$Cfg.BackupSubdir)
        $targets = @($cold, $one) | Where-Object { $_ }
    }
    $targets = @($targets | Select-Object -Unique)

    $newest = @()
    $missingTargets = @()
    $targetIndex = -1
    foreach ($t in $targets) {
        $targetIndex++
        if (-not (Test-Path $t)) { $missingTargets += $t; continue }
        $a = @(Get-ChildItem $t -Filter 'bili-archive-*' -File -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -match '^bili-archive-[0-9]{8}-[0-9]{4}\.(7z|zip)$' } |
               Sort-Object LastWriteTime -Descending)
        $script:Counts['backupCount' + $targetIndex] = $a.Count
        if ($a.Count -gt 0) {
            $newest += [pscustomobject]@{ Target = $t; File = $a[0].FullName; Name = $a[0].Name; Time = $a[0].LastWriteTime; MB = [math]::Round($a[0].Length / 1MB, 2) }
        }
    }

    if ($newest.Count -eq 0) {
        Add-Result 'backup' 'ERROR' 'no archive found in any backup target'
    } else {
        $newest = @($newest | Sort-Object Time -Descending)
        $top = $newest[0]
        $age = Get-AgeDays $top.Time
        $script:Counts['backupNewest'] = $top.File
        $script:Counts['backupNewestAgeDays'] = $age
        $script:Counts['backupNewestMB'] = $top.MB
        $names = @($newest | ForEach-Object { $_.Name } | Select-Object -Unique)
        if ($missingTargets.Count -gt 0) {
            Add-Result 'backup.targets' 'WARN' ('target(s) missing: ' + ($missingTargets -join '; '))
        } elseif ($names.Count -gt 1) {
            Add-Result 'backup.targets' 'WARN' 'targets hold different newest archives; one mirror is behind'
        } else {
            Add-Result 'backup.targets' 'OK' ($targets.Count.ToString() + ' target(s) share the newest archive')
        }
        if ($age -gt $BackupErrorDays) {
            Add-Result 'backup.age' 'ERROR' ('newest archive is ' + $age + ' day(s) old (' + $top.Name + ')')
        } elseif ($age -gt $BackupMaxDays) {
            Add-Result 'backup.age' 'WARN' ('newest archive is ' + $age + ' day(s) old (' + $top.Name + ')')
        } else {
            Add-Result 'backup.age' 'OK' ('newest ' + $top.Name + ', ' + $top.MB + ' MB, ' + $age + ' day(s) old')
        }
        foreach ($n in $newest) {
            if ($n.Time -lt (Get-Date).AddDays(-$BackupErrorDays)) {
                Add-Result ('backup.old') 'WARN' ('only old archives at ' + $n.Target)
            }
        }
    }
}

# -------------------------------------------------------------------- disk ---

$dataFree = Get-FreeGb $DataRoot
$script:Counts['dataFreeGb'] = $dataFree
if ($null -ne $dataFree) {
    if ($dataFree -lt 2) {
        Add-Result 'disk.data' 'WARN' ('only ' + $dataFree + ' GB free on the data volume')
    } else {
        Add-Result 'disk.data' 'OK' ('' + $dataFree + ' GB free on the data volume')
    }
}
if (-not $SkipBackup -and $targets -and $targets.Count -gt 0) {
    $bf = Get-FreeGb $targets[0]
    if ($null -ne $bf) {
        $script:Counts['backupFreeGb'] = $bf
        if ($bf -lt 2) {
            Add-Result 'disk.backup' 'WARN' ('only ' + $bf + ' GB free on the backup volume')
        } else {
            Add-Result 'disk.backup' 'OK' ('' + $bf + ' GB free on the backup volume')
        }
    }
}

# -------------------------------------------------------------------- logs ---

if (Test-Path $DirLog) {
    $logs = @(Get-ChildItem $DirLog -Filter 'collect-*.log' -File -ErrorAction SilentlyContinue)
    $recent = @($logs | Where-Object { $_.LastWriteTime -gt (Get-Date).AddDays(-7) })
    $script:Counts['logFiles'] = $logs.Count
    $script:Counts['logRecent7d'] = $recent.Count
    $days = @($recent | ForEach-Object { $_.LastWriteTime.ToString('yyyy-MM-dd') } | Select-Object -Unique)
    $script:Counts['logDays7d'] = $days.Count
    if ($logs.Count -eq 0) {
        Add-Result 'logs' 'WARN' 'no collection logs yet'
    } elseif ($days.Count -lt 2 -and $recent.Count -gt 0) {
        Add-Result 'logs' 'INFO' ('collection ran on ' + $days.Count + ' day(s) in the last 7')
    } else {
        Add-Result 'logs' 'OK' ($recent.Count.ToString() + ' run(s) on ' + $days.Count + ' day(s) in the last 7')
    }
}

# ----------------------------------------------------------------- summary ---

$ok = @($script:Results | Where-Object { $_.status -eq 'OK' }).Count
$warn = @($script:Results | Where-Object { $_.status -eq 'WARN' }).Count
$err = @($script:Results | Where-Object { $_.status -eq 'ERROR' }).Count
$info = @($script:Results | Where-Object { $_.status -eq 'INFO' }).Count
$elapsed = [math]::Round($script:Clock.Elapsed.TotalSeconds, 2)
$script:Clock.Stop()

if ($script:Quiet) {
    $report = [pscustomobject]@{
        schema    = 1
        generated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        dataRoot  = $DataRoot
        duration  = $elapsed
        summary   = [pscustomobject]@{ ok = $ok; warn = $warn; error = $err; info = $info }
        counts    = $script:Counts
        checks    = @($script:Results)
    }
    $report | ConvertTo-Json -Depth 6
} else {
    Write-Host ''
    $line = 'doctor: ' + $ok + ' ok, ' + $warn + ' warn, ' + $err + ' error, ' + $info + ' info in ' + $elapsed + 's'
    if ($err -gt 0) { Write-Host $line -ForegroundColor Red }
    elseif ($warn -gt 0) { Write-Host $line -ForegroundColor Yellow }
    else { Write-Host $line -ForegroundColor Green }
    Write-Host ('report? rerun with -Json to get the same numbers as JSON.') -ForegroundColor DarkGray
}

if ($err -gt 0) { exit 1 }
exit 0
