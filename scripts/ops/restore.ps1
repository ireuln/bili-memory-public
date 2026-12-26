#requires -version 5.1
<#
  restore.ps1 - verify a backup archive and extract it to a scratch folder.

  The archive made by backup-package.ps1 carries MANIFEST.json: one entry per
  file with its byte count and SHA-256. This script opens the newest archive
  (or -Archive), extracts it somewhere harmless, and checks every entry before
  you trust it.

  It never writes into DataRoot. Restoring is a two-step operation on purpose:
  verify first, then copy the files you actually want. A half-overwritten live
  archive is worse than no restore at all.

  Checks:
    archive    header / CRC readable (7z t, or a full read for ZIP)
    manifest   every listed file exists, has the right size and SHA-256
    extras     files on disk that the manifest does not know about
    rows       every jsonl line parses; row counts for history and favourites
    live       optional: compare archive row counts with the current DataRoot

  Examples:
    .\scripts\ops\restore.ps1                      # newest archive -> %TEMP%\bili-restore-*
    .\scripts\ops\restore.ps1 -VerifyOnly          # integrity check without extraction
    .\scripts\ops\restore.ps1 -Archive D:\...\bili-archive-20261028-0018.7z -Clean
    .\scripts\ops\restore.ps1 -CompareLive         # how much would a restore change?

  Exit codes: 0 verified, 1 verification failed, 2 no archive / config missing,
  3 extraction failed.

  NOTE: pure ASCII on purpose. Windows PowerShell 5.1 decodes BOM-less .ps1 as
  GBK; one non-ASCII byte here would break parsing.
#>
[CmdletBinding()]
param(
    [string]$Archive = '',
    [string]$Dest = '',
    [switch]$VerifyOnly,
    [switch]$Clean,
    [switch]$CompareLive,
    [switch]$Force,
    [switch]$Json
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
$script:Clock = [System.Diagnostics.Stopwatch]::StartNew()

function Write-Step {
    param([string]$Status, [string]$Id, [string]$Message, [string]$Color = 'Gray')
    if ($script:Quiet) { return }
    $tag = '[' + $Status + ']'
    Write-Host ($tag.PadRight(8) + $Id.PadRight(12) + ' ') -NoNewline -ForegroundColor $Color
    Write-Host $Message
}

function Get-Sha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try { $hash = $sha.ComputeHash($fs) } finally { $fs.Dispose() }
    } finally { $sha.Dispose() }
    return ([System.BitConverter]::ToString($hash) -replace '-', '').ToLowerInvariant()
}

function Get-JsonlStats {
    param([string]$Path)
    $rows = 0
    $bad = 0
    if (-not (Test-Path $Path)) { return [pscustomobject]@{ Rows = 0; Bad = 0; Missing = $true } }
    foreach ($line in [System.IO.File]::ReadLines($Path)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $rows++
        try { $null = $line | ConvertFrom-Json } catch { $bad++ }
    }
    return [pscustomobject]@{ Rows = $rows; Bad = $bad; Missing = $false }
}

function Get-FreeGb {
    param([string]$Path)
    try {
        $root = [System.IO.Path]::GetPathRoot([System.IO.Path]::GetFullPath($Path))
        $d = New-Object System.IO.DriveInfo($root)
        if (-not $d.IsReady) { return $null }
        return [math]::Round($d.AvailableFreeSpace / 1GB, 1)
    } catch { return $null }
}

function Invoke-SevenZip {
    # Redirecting a native command's stderr under ErrorActionPreference=Stop
    # turns the first stderr line into a terminating error, which would abort
    # the script before it can report "this archive is damaged". Drop to
    # Continue for the call, capture both streams, and always restore the
    # preference.
    param([string[]]$SevenArgs)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $code = -1
    $text = @()
    try {
        $text = @(& $SevenZip @SevenArgs 2>&1)
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{
        Exit   = $code
        Output = @($text | ForEach-Object { [string]$_ })
    }
}

function Fail {
    param([string]$Message, [int]$Code)
    if ($script:Quiet) {
        [pscustomobject]@{
            schema = 1; generated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            ok = $false; error = $Message
        } | ConvertTo-Json -Depth 4
    } else {
        Write-Host ('ERROR: ' + $Message) -ForegroundColor Red
    }
    exit $Code
}

# ------------------------------------------------------------------ config ---

$cfgFile = Join-Path $Root 'config.json'
$Cfg = $null
if (Test-Path $cfgFile) {
    try { $Cfg = [System.IO.File]::ReadAllText($cfgFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
}
if (-not $Cfg) { Fail 'config.json is missing or does not parse.' 2 }

$DataRoot = [string]$Cfg.DataRoot
$SevenZip = ''
$sevenCfg = [string]$Cfg.SevenZip
if ($sevenCfg -and (Test-Path $sevenCfg)) { $SevenZip = $sevenCfg }
if (-not $SevenZip) {
    foreach ($candidate in @('C:\Program Files\7-Zip\7z.exe', 'C:\Program Files (x86)\7-Zip\7z.exe')) {
        if (Test-Path $candidate) { $SevenZip = $candidate; break }
    }
}

# Password is only used to open the archive; it is never printed.
$Password = ''
$secretFile = Join-Path $Root 'backup-secret.json'
if (Test-Path $secretFile) {
    try {
        $secret = [System.IO.File]::ReadAllText($secretFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($secret.Password) { $Password = [string]$secret.Password }
    } catch { }
}

# ------------------------------------------------------------------ locate ---

if (-not $Archive) {
    $targets = @()
    if ($Cfg.BackupTargets) {
        foreach ($t in @($Cfg.BackupTargets)) {
            $tp = if ($t -is [string]) { $t } elseif ($t.Path) { [string]$t.Path } else { '' }
            if ($tp) { $targets += $tp }
        }
    }
    if ($targets.Count -eq 0) {
        $targets = @([string]$Cfg.ColdBackup, (Join-Path ([string]$Cfg.OneDrive) ([string]$Cfg.BackupSubdir)))
    }
    $candidates = @()
    foreach ($t in @($targets | Select-Object -Unique)) {
        if (-not (Test-Path $t)) { continue }
        $candidates += @(Get-ChildItem $t -Filter 'bili-archive-*' -File -ErrorAction SilentlyContinue |
                         Where-Object { $_.Name -match '^bili-archive-[0-9]{8}-[0-9]{4}\.(7z|zip)$' })
    }
    if ($candidates.Count -eq 0) { Fail 'No bili-archive-*.7z or *.zip found in any backup target. Use -Archive <path>.' 2 }
    $latest = @($candidates | Sort-Object LastWriteTime -Descending)[0]
    $Archive = $latest.FullName
} else {
    if (-not [System.IO.Path]::IsPathRooted($Archive)) { $Archive = Join-Path $Root $Archive }
    if (-not (Test-Path $Archive)) { Fail ('archive not found: ' + $Archive) 2 }
    $Archive = (Resolve-Path $Archive).Path
}

$ArchiveItem = Get-Item $Archive
$sizeMb = [math]::Round($ArchiveItem.Length / 1MB, 2)
$isZip = $ArchiveItem.Extension.ToLowerInvariant() -eq '.zip'
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'

if (-not $script:Quiet) {
    Write-Host ''
    Write-Host 'B-Impression restore check' -ForegroundColor Cyan
    Write-Host ('archive : ' + $Archive) -ForegroundColor DarkGray
    Write-Host ('          ' + $sizeMb + ' MB, ' + $ArchiveItem.LastWriteTime.ToString('yyyy-MM-dd HH:mm')) -ForegroundColor DarkGray
}

$result = [ordered]@{
    schema       = 1
    generated    = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    archive      = $Archive
    sizeMB       = $sizeMb
    archiveTime  = $ArchiveItem.LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
    mode         = $(if ($VerifyOnly) { 'verify' } else { 'extract' })
    dest         = ''
    ok           = $false
    verified     = 0
    missing      = 0
    mismatched   = 0
    extra        = 0
    historyRows  = 0
    favoriteRows = 0
    watchLaterRows = 0
    badLines     = 0
    compare      = $null
    error        = ''
}

# ------------------------------------------------------------- verify-only ---

$extractOk = $false
if ($VerifyOnly) {
    $ok = $false
    if ($isZip) {
        try {
            Add-Type -AssemblyName System.IO.Compression.FileSystem
            $zip = [System.IO.Compression.ZipFile]::OpenRead($Archive)
            try {
                $buf = New-Object byte[] 1048576
                foreach ($e in $zip.Entries) {
                    if ($e.Name -eq '' -and $e.Length -eq 0) { continue }
                    $s = $e.Open()
                    try { while (($n = $s.Read($buf, 0, $buf.Length)) -gt 0) { } } finally { $s.Dispose() }
                }
                $ok = $true
            } finally { $zip.Dispose() }
        } catch {
            $result.error = $_.Exception.Message
        }
    } else {
        if (-not $SevenZip) { Fail '7-Zip is required to test a .7z archive.' 2 }
        $sevenArgs = @('t', $Archive, '-y', '-bso0', '-bsp0')
        if ($Password) { $sevenArgs += ('-p' + $Password) } else { $sevenArgs += '-p' }
        $run = Invoke-SevenZip $sevenArgs
        $ok = ($run.Exit -eq 0)
        if (-not $ok) { $result.error = (($run.Output | Select-Object -Last 3) -join ' ') }
    }
    $result.ok = $ok
    if ($ok) {
        $result.verified = 1
        Write-Step 'OK' 'archive' 'header and payload read without errors' 'Green'
    } else {
        Write-Step 'ERROR' 'archive' ('integrity test failed: ' + $result.error) 'Red'
    }
} else {
    # ------------------------------------------------------------- extract ---

    if (-not $Dest) {
        $Dest = Join-Path ([System.IO.Path]::GetTempPath()) ('bili-restore-' + $stamp)
    } else {
        if (-not [System.IO.Path]::IsPathRooted($Dest)) { $Dest = Join-Path $Root $Dest }
    }
    $Dest = [System.IO.Path]::GetFullPath($Dest).TrimEnd('\')

    if ($DataRoot) {
        $liveFull = [System.IO.Path]::GetFullPath($DataRoot).TrimEnd('\')
        if ($Dest -eq $liveFull -or $Dest.StartsWith($liveFull + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            Fail 'Refusing to extract inside DataRoot; choose a scratch folder instead.' 2
        }
    }

    if (Test-Path $Dest) {
        $existing = @(Get-ChildItem $Dest -Force -ErrorAction SilentlyContinue)
        if ($existing.Count -gt 0 -and -not $Force) {
            Fail ('destination is not empty: ' + $Dest + ' (use -Force or another -Dest)') 2
        }
    } else {
        New-Item -ItemType Directory -Force -Path $Dest | Out-Null
    }
    $result.dest = $Dest
    Write-Step 'INFO' 'extract' ('-> ' + $Dest) 'DarkGray'

    $extractOk = $false
    $extractError = ''
    if ($isZip) {
        try {
            Expand-Archive -LiteralPath $Archive -DestinationPath $Dest -Force -ErrorAction Stop
            $extractOk = $true
        } catch { $extractError = $_.Exception.Message }
    } else {
        if (-not $SevenZip) { Fail '7-Zip is required to extract a .7z archive.' 2 }
        $sevenArgs = @('x', $Archive, ('-o' + $Dest), '-y', '-bso0', '-bsp0')
        if ($Password) { $sevenArgs += ('-p' + $Password) } else { $sevenArgs += '-p' }
        $run = Invoke-SevenZip $sevenArgs
        if ($run.Exit -eq 0) { $extractOk = $true }
        else { $extractError = (($run.Output | Select-Object -Last 3) -join ' ') }
    }

    if (-not $extractOk) {
        $result.error = $extractError
        Write-Step 'ERROR' 'extract' ('failed: ' + $extractError) 'Red'
    } else {
        Write-Step 'OK' 'extract' 'archive unpacked' 'Green'

        # ----------------------------------------------------------- manifest ---

        $manifestPath = Join-Path $Dest 'MANIFEST.json'
        $entries = @()
        if (-not (Test-Path $manifestPath)) {
            $result.error = 'MANIFEST.json missing from the archive'
            Write-Step 'ERROR' 'manifest' 'MANIFEST.json missing from the archive' 'Red'
        } else {
            $manifest = $null
            try { $manifest = [System.IO.File]::ReadAllText($manifestPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
            if (-not $manifest) {
                $result.error = 'MANIFEST.json does not parse'
                Write-Step 'ERROR' 'manifest' 'MANIFEST.json does not parse' 'Red'
            } else {
                $entries = @($manifest)
            }
        }

        $badPaths = 0
        if ($entries.Count -gt 0) {
            $expected = @{}
            foreach ($e in $entries) {
                $p = [string]$e.path
                if (-not $p) { $badPaths++; continue }
                $rel = ($p -replace '/', '\').TrimStart('\')
                if ($rel -match '(^|\\)\.\.(\\|$)' -or [System.IO.Path]::IsPathRooted($rel)) {
                    $badPaths++
                    continue
                }
                $expected[$rel] = $e
            }

            $verified = 0
            $missing = 0
            $mismatched = 0
            $missingSamples = New-Object System.Collections.ArrayList
            $mismatchSamples = New-Object System.Collections.ArrayList
            foreach ($rel in $expected.Keys) {
                $full = Join-Path $Dest $rel
                if (-not (Test-Path -LiteralPath $full -PathType Leaf)) {
                    $missing++
                    if ($missingSamples.Count -lt 5) { [void]$missingSamples.Add($rel) }
                    continue
                }
                $item = Get-Item -LiteralPath $full
                $hash = Get-Sha256 $full
                $want = ([string]$expected[$rel].sha256).ToLowerInvariant()
                $wantBytes = [int64]$expected[$rel].bytes
                if ($item.Length -ne $wantBytes -or $hash -ne $want) {
                    $mismatched++
                    if ($mismatchSamples.Count -lt 5) { [void]$mismatchSamples.Add($rel) }
                } else {
                    $verified++
                }
            }

            $actualSet = @{}
            foreach ($f in @(Get-ChildItem $Dest -Recurse -File -ErrorAction SilentlyContinue)) {
                $rel = $f.FullName.Substring($Dest.Length + 1)
                $actualSet[$rel] = 1
            }
            $extra = 0
            $extraSamples = New-Object System.Collections.ArrayList
            foreach ($rel in $actualSet.Keys) {
                if ($rel -eq 'MANIFEST.json') { continue }
                if (-not $expected.ContainsKey($rel)) {
                    $extra++
                    if ($extraSamples.Count -lt 5) { [void]$extraSamples.Add($rel) }
                }
            }

            $result.verified = $verified
            $result.missing = $missing
            $result.mismatched = $mismatched
            $result.extra = $extra

            if ($badPaths -gt 0) {
                Write-Step 'ERROR' 'manifest' ($badPaths.ToString() + ' unsafe path(s) in MANIFEST.json') 'Red'
            }
            if ($missing -gt 0) {
                Write-Step 'ERROR' 'manifest' ($missing.ToString() + ' file(s) missing, e.g. ' + (($missingSamples | Select-Object -First 3) -join ', ')) 'Red'
            }
            if ($mismatched -gt 0) {
                Write-Step 'ERROR' 'manifest' ($mismatched.ToString() + ' file(s) size/SHA-256 mismatch, e.g. ' + (($mismatchSamples | Select-Object -First 3) -join ', ')) 'Red'
            }
            if ($extra -gt 0) {
                Write-Step 'WARN' 'manifest' ($extra.ToString() + ' extra file(s) not in the manifest, e.g. ' + (($extraSamples | Select-Object -First 3) -join ', ')) 'Yellow'
            }
            if ($badPaths -eq 0 -and $missing -eq 0 -and $mismatched -eq 0) {
                Write-Step 'OK' 'manifest' ($verified.ToString() + ' file(s), every size and SHA-256 matches') 'Green'
            }
        }

        # --------------------------------------------------------------- rows ---

        $histRows = 0
        $histBad = 0
        $histFiles = @()
        foreach ($d in @('bili\history', 'bili\favorites')) {
            $dir = Join-Path $Dest $d
            if (-not (Test-Path $dir)) { continue }
            $histFiles += @(Get-ChildItem $dir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)
        }
        $masterName = 'favorites-master.jsonl'
        if ($Cfg.Text -and $Cfg.Text.masterFile) { $masterName = [string]$Cfg.Text.masterFile }
        $laterName = 'watch-later.jsonl'
        if ($Cfg.Text -and $Cfg.Text.watchLaterFile) { $laterName = [string]$Cfg.Text.watchLaterFile }

        foreach ($f in $histFiles) {
            $st = Get-JsonlStats $f.FullName
            if ($f.DirectoryName -like '*\favorites') {
                $result.favoriteRows += $st.Rows
            } elseif ($f.Name -eq $laterName) {
                $result.watchLaterRows += $st.Rows
            } else {
                $result.historyRows += $st.Rows
            }
            $histBad += $st.Bad
        }
        $result.badLines = $histBad

        if ($histBad -gt 0) {
            Write-Step 'ERROR' 'rows' ($histBad.ToString() + ' jsonl line(s) do not parse') 'Red'
        } elseif ($histFiles.Count -gt 0) {
            $laterNote = ''
            if ($result.watchLaterRows -gt 0) { $laterNote = ', watch-later ' + $result.watchLaterRows.ToString('N0') }
            Write-Step 'OK' 'rows' ('history ' + $result.historyRows.ToString('N0') + ', favourites ' + $result.favoriteRows.ToString('N0') + $laterNote + ', all jsonl parses') 'Green'
        } else {
            Write-Step 'WARN' 'rows' 'no history/favourites jsonl found in the archive' 'Yellow'
        }

        # ------------------------------------------------------------ compare ---

        if ($CompareLive -and $DataRoot -and (Test-Path $DataRoot)) {
            $liveHist = 0
            $histDirName = 'history'
            $favDirName = 'favorites'
            if ($Cfg.Dirs -and $Cfg.Dirs.History) { $histDirName = [string]$Cfg.Dirs.History }
            if ($Cfg.Dirs -and $Cfg.Dirs.Fav) { $favDirName = [string]$Cfg.Dirs.Fav }
            $liveHistDir = Join-Path $DataRoot $histDirName
            if (Test-Path $liveHistDir) {
                foreach ($mf in @(Get-ChildItem $liveHistDir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue |
                                  Where-Object { $_.Name -match '^[0-9]{4}-[0-9]{2}\.jsonl$' })) {
                    $liveHist += (Get-JsonlStats $mf.FullName).Rows
                }
            }
            $liveFav = 0
            $liveMaster = Join-Path (Join-Path $DataRoot $favDirName) $masterName
            if (Test-Path $liveMaster) { $liveFav = (Get-JsonlStats $liveMaster).Rows }

            $result.compare = [pscustomobject]@{
                liveHistory       = $liveHist
                liveFavorites     = $liveFav
                historyDelta      = ($result.historyRows - $liveHist)
                favoritesDelta    = ($result.favoriteRows - $liveFav)
            }
            Write-Step 'INFO' 'compare' ('live history ' + $liveHist.ToString('N0') + ' (archive ' + $(if (($result.historyRows - $liveHist) -ge 0) { '+' } else { '' }) + ($result.historyRows - $liveHist).ToString('N0') + '), favourites ' + $liveFav.ToString('N0') + ' (archive ' + $(if (($result.favoriteRows - $liveFav) -ge 0) { '+' } else { '' }) + ($result.favoriteRows - $liveFav).ToString('N0') + ')') 'DarkGray'
        }

        $result.ok = ($result.missing -eq 0 -and $result.mismatched -eq 0 -and $result.badLines -eq 0 -and $result.verified -gt 0 -and $result.error -eq '' -and $badPaths -eq 0)
    }
}

$result.duration = [math]::Round($script:Clock.Elapsed.TotalSeconds, 2)
$script:Clock.Stop()

if ($result.ok) {
    if (-not $script:Quiet) {
        Write-Host ''
        if ($VerifyOnly) {
            Write-Host ('restore: archive is intact (' + $result.duration + 's).') -ForegroundColor Green
        } else {
            Write-Host ('restore: verified ' + $result.verified + ' file(s) in ' + $result.duration + 's.') -ForegroundColor Green
            if ($Clean) {
                Remove-Item -LiteralPath $result.dest -Recurse -Force
                Write-Host ('extracted folder removed (-Clean).') -ForegroundColor DarkGray
            } else {
                Write-Host ('files kept at: ' + $result.dest) -ForegroundColor DarkGray
                Write-Host 'To restore: close the tray, copy the jsonl files you need, keep a copy of the current DataRoot first.' -ForegroundColor DarkGray
            }
        }
    }
} elseif (-not $script:Quiet) {
    Write-Host ''
    Write-Host 'restore: verification FAILED; do not use this archive yet.' -ForegroundColor Red
    if ($result.dest -and -not $VerifyOnly) { Write-Host ('files kept for inspection: ' + $result.dest) -ForegroundColor DarkGray }
}

if ($script:Quiet) {
    [pscustomobject]$result | ConvertTo-Json -Depth 5
}

if ($result.ok) { exit 0 }
if (-not $VerifyOnly -and -not $extractOk) { exit 3 }
exit 1

