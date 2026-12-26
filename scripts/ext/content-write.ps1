#requires -version 5.1
<#
  content-write.ps1 - fill the optional content layer from material you already have.

  WHY THIS IS NOT IN THE RELEASE PACKAGE
  The content-layer document (docs, Chinese file name) says the project defines
  fetch into it. This script is the owner's own writer: it takes files produced
  by whatever downloader you use (BBDown, yt-dlp, a userscript, your own
  screenshots) and normalizes them into the documented contract. It is not
  packaged, not referenced by build-release.ps1, and it never talks to the
  network.

  WHAT IT DOES
    staging\<anything> [BV1xxxxxxxxx].srt|.vtt|.ass   -> content\<BV>\subtitle.txt
    staging\<anything> [BV1xxxxxxxxx].xml             -> content\<BV>\danmaku-summary.json
    staging\<anything> [BV1xxxxxxxxx].jpg|.png         -> content\<BV>\sheet.jpg
                                                       -> content\<BV>\meta.json (always)
  meta.json is built from the archive itself through query.ps1 (title, up,
  duration), so there is no second metadata source to drift.

  WHAT IT NEVER DOES
    - never touches notes.json (that file is yours or your AI's; it survives)
    - never deletes anything, never writes outside <DataRoot>\<content>\
    - never downloads, no cookies, no browser, no Bilibili API

  SUBTITLE FORMAT (pinned in the content-layer document)
    one cue per line:  [HH:MM:SS] text
    SRT/VTT/ASS are converted; styling tags are stripped, escapes unwrapped.

  DANMAKU SUMMARY
    per_minute[i] counts danmaku in [i*60, i*60+60), length = ceil(duration/60).
    hot[] = the 20 densest 10-second buckets, each { t: bucket start, text:
    most frequent line in that bucket, count: danmaku in that bucket }.
    Raw XML is not kept: an hour-long XML is 5-10 MB of low-density text.

  USAGE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File content-write.ps1 `
        -Staging D:\bbdown-out -DryRun
    ... -Staging D:\bbdown-out                       # write for real
    ... -Staging D:\bbdown-out -DataRoot D:\test-root # test against a scratch root
    ... -Validate -DataRoot D:\test-root             # check an existing layer
    ... -Validate -Json                              # machine-readable result

  Exit codes: 0 ok, 1 validation problems, 2 usage/config, 3 nothing to import,
  4 a write failed.

  NOTE: pure ASCII on purpose (Windows PowerShell 5.1 reads BOM-less .ps1 as GBK).
#>
[CmdletBinding()]
param(
    [string]$Staging = '',
    [string]$DataRoot = '',
    [string]$BiliRoot = '',
    [switch]$Validate,
    [switch]$DryRun,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

$script:Utf8 = New-Object System.Text.UTF8Encoding($false)
try {
    [Console]::OutputEncoding = $script:Utf8
    $OutputEncoding = $script:Utf8
}
catch { }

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
$script:ScriptDir = $Root
$script:WriterName = 'content-write.ps1'
$script:Problems = New-Object System.Collections.ArrayList
$script:Warnings = New-Object System.Collections.ArrayList

function Write-Line {
    param([string]$Text)
    if (-not $Json) { Write-Host $Text }
}

function Add-Problem {
    param([string]$Text)
    [void]$script:Problems.Add($Text)
}

function Add-Warning {
    param([string]$Text)
    [void]$script:Warnings.Add($Text)
}

function Stop-WithError {
    param([string]$Text, [int]$Code)
    if ($Json) {
        $out = [ordered]@{ schema = 1; ok = $false; error = $Text; problems = @($script:Problems); warnings = @($script:Warnings) }
        [Console]::Out.WriteLine(($out | ConvertTo-Json -Depth 6))
    }
    else {
        Write-Host ('ERROR: ' + $Text)
    }
    exit $Code
}

# --- config -------------------------------------------------------------------

$script:BiliRoot = $BiliRoot
# In the repo checkout no configuration is needed; running from elsewhere needs
# -BiliRoot or a config.json in the repo root.
if (-not $script:BiliRoot -and (Test-Path -LiteralPath (Get-BiliScriptPath -Name 'query.ps1' -Root $Root))) {
    $script:BiliRoot = $script:ScriptDir
}
if (-not $script:BiliRoot) {
    $local = Join-Path $script:ScriptDir 'config.json'
    if (Test-Path -LiteralPath $local) {
        try {
            $lc = [System.IO.File]::ReadAllText($local, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ($lc.BiliRoot) { $script:BiliRoot = [string]$lc.BiliRoot }
        }
        catch { }
    }
}
if (-not $script:BiliRoot) {
    Stop-WithError ('no BiliRoot. Pass -BiliRoot <repo path>, or put {"BiliRoot":"<repo path>"} in ' + (Join-Path $script:ScriptDir 'config.json')) 2
}
$script:QueryScript = Get-BiliScriptPath -Name 'query.ps1' -Root $script:BiliRoot
if (-not (Test-Path -LiteralPath $script:QueryScript)) {
    Stop-WithError ('query.ps1 not found under BiliRoot: ' + $script:BiliRoot) 2
}

$script:ContentRoot = ''
if ($DataRoot) {
    $script:ContentRoot = Join-Path $DataRoot 'content'
}
else {
    $repoCfg = Join-Path $script:BiliRoot 'config.json'
    if (-not (Test-Path -LiteralPath $repoCfg)) { Stop-WithError ('config.json not found under ' + $script:BiliRoot) 2 }
    $cfg = [System.IO.File]::ReadAllText($repoCfg, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if (-not $cfg.DataRoot) { Stop-WithError 'config.json has no DataRoot' 2 }
    $dirName = 'content'
    if ($cfg.Dirs -and $cfg.Dirs.Content) { $dirName = [string]$cfg.Dirs.Content }
    $script:ContentRoot = Join-Path ([string]$cfg.DataRoot) $dirName
}
$script:ContentRoot = [System.IO.Path]::GetFullPath($script:ContentRoot)

# --- helpers ------------------------------------------------------------------

function Write-Utf8File {
    param([string]$Path, [string]$Text)
    $tmp = $Path + '.tmp'
    [System.IO.File]::WriteAllText($tmp, $Text, $script:Utf8)
    Move-Item -LiteralPath $tmp -Destination $Path -Force
}

function Write-JsonFile {
    param([string]$Path, $Object)
    $text = $Object | ConvertTo-Json -Depth 8
    Write-Utf8File -Path $Path -Text ($text + "`n")
}

function Test-JpegBytes {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    $fs = [System.IO.File]::OpenRead($Path)
    try {
        if ($fs.Length -lt 3) { return $false }
        $b = New-Object byte[] 3
        [void]$fs.Read($b, 0, 3)
        return ($b[0] -eq 0xFF -and $b[1] -eq 0xD8 -and $b[2] -eq 0xFF)
    }
    finally { $fs.Dispose() }
}

function Get-BvidFromName {
    param([string]$Name)
    $m = [regex]::Match($Name, 'BV[0-9A-Za-z]{10}')
    if ($m.Success) { return $m.Value }
    return ''
}

# --- meta from the archive ----------------------------------------------------
# One query.ps1 call per bvid, cached; the JSON envelope is its contract, so meta
# stays consistent with whatever the archive says today.

$script:MetaCache = @{}

function Get-ArchiveItem {
    param([string]$Bvid)
    if ($script:MetaCache.ContainsKey($Bvid)) { return $script:MetaCache[$Bvid] }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'powershell.exe'
    $argLine = '-NoProfile -ExecutionPolicy Bypass -File "' + $script:QueryScript + '" -Bvid "' + $Bvid + '" -Source both -Limit 1 -Json'
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $script:Utf8
    $psi.StandardErrorEncoding = $script:Utf8
    $proc = [System.Diagnostics.Process]::Start($psi)
    try { $proc.StandardInput.Close() } catch { }
    $outText = $proc.StandardOutput.ReadToEnd()
    $errText = $proc.StandardError.ReadToEnd()
    [void]$proc.WaitForExit(30000)
    if (-not $proc.HasExited) { try { $proc.Kill() } catch { } }
    $code = -1
    if ($proc.HasExited) { $code = $proc.ExitCode }
    $proc.Dispose()

    $item = $null
    if ($code -eq 0) {
        try {
            $envl = $outText | ConvertFrom-Json
            if ($envl.items -and @($envl.items).Count -gt 0) { $item = @($envl.items)[0] }
        }
        catch { }
    }
    else {
        Add-Warning ('query.ps1 failed for ' + $Bvid + ' (exit ' + $code + '): ' + ($outText + ' ' + $errText).Trim())
    }
    $script:MetaCache[$Bvid] = $item
    return $item
}

# --- subtitle converters ------------------------------------------------------
# Every converter returns an array of lines "[HH:MM:SS] text"; blank cues dropped.

function Format-Stamp {
    param([double]$Seconds)
    if ($Seconds -lt 0) { $Seconds = 0 }
    $total = [int][Math]::Floor($Seconds)
    $h = [int][Math]::Floor($total / 3600)
    $m = [int][Math]::Floor(($total % 3600) / 60)
    $s = $total % 60
    return ('{0:00}:{1:00}:{2:00}' -f $h, $m, $s)
}

function Clear-SubtitleText {
    param([string]$Text)
    $t = $Text
    $t = $t -replace '<[^>]*>', ''          # srt/vtt styling
    $t = $t -replace '\{\\[^}]*\}', ''      # ass overrides
    $t = $t -replace '\\N', ' '
    $t = $t -replace '\\n', ' '
    $t = $t -replace '\s+', ' '
    return $t.Trim()
}

function ConvertFrom-TimeText {
    # Accepts 00:00:01,000 / 00:00:01.000 / 0:00:01.00 (ass) and returns seconds.
    param([string]$Text)
    $t = $Text.Trim()
    $m = [regex]::Match($t, '^(?:(\d+):)?(\d{1,2}):(\d{1,2})[.,](\d{1,3})$')
    if (-not $m.Success) {
        $m2 = [regex]::Match($t, '^(?:(\d+):)?(\d{1,2}):(\d{1,2})$')
        if (-not $m2.Success) { return $null }
        $h = 0
        if ($m2.Groups[1].Success) { $h = [int]$m2.Groups[1].Value }
        return [double]($h * 3600 + [int]$m2.Groups[2].Value * 60 + [int]$m2.Groups[3].Value)
    }
    $hh = 0
    if ($m.Groups[1].Success) { $hh = [int]$m.Groups[1].Value }
    $mm = [int]$m.Groups[2].Value
    $ss = [int]$m.Groups[3].Value
    $frac = [double]('0.' + $m.Groups[4].Value)
    return [double]($hh * 3600 + $mm * 60 + $ss + $frac)
}

function ConvertFrom-SrtLike {
    param([string]$Path)
    $lines = [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)
    $result = New-Object System.Collections.ArrayList
    $currentStart = $null
    $buffer = New-Object System.Collections.ArrayList
    $flush = {
        if ($null -ne $currentStart -and $buffer.Count -gt 0) {
            $text = Clear-SubtitleText ($buffer -join ' ')
            if ($text) { [void]$result.Add(('[' + (Format-Stamp $currentStart) + '] ' + $text)) }
        }
        $buffer.Clear()
    }
    foreach ($raw in $lines) {
        $line = $raw.TrimEnd()
        $arrow = $line.IndexOf('-->')
        if ($arrow -gt 0) {
            & $flush
            $startPart = $line.Substring(0, $arrow).Trim()
            $currentStart = ConvertFrom-TimeText $startPart
            continue
        }
        if ($line -match '^\s*$') { & $flush; $currentStart = $null; continue }
        if ($line -match '^\d+$') { continue }               # srt cue index
        if ($line -match '^WEBVTT') { continue }
        if ($line -match '^(NOTE|STYLE|REGION)\b') { continue }
        if ($null -ne $currentStart) { [void]$buffer.Add($line) }
    }
    & $flush
    return , $result.ToArray()
}

function ConvertFrom-Ass {
    param([string]$Path)
    $lines = [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)
    $result = New-Object System.Collections.ArrayList
    foreach ($line in $lines) {
        if (-not $line.StartsWith('Dialogue:')) { continue }
        $body = $line.Substring(9).Trim()
        # Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        $parts = $body.Split(',', 10)
        if ($parts.Count -lt 10) { continue }
        $start = ConvertFrom-TimeText $parts[1].Trim()
        if ($null -eq $start) { continue }
        $text = Clear-SubtitleText $parts[9]
        if ($text) { [void]$result.Add(('[' + (Format-Stamp $start) + '] ' + $text)) }
    }
    return , $result.ToArray()
}


# --- danmaku ------------------------------------------------------------------

function ConvertFrom-DanmakuXml {
    param([string]$Path, [int]$Duration)
    $xml = New-Object System.Xml.XmlDocument
    $xml.PreserveWhitespace = $false
    $xml.Load($Path)
    $nodes = $xml.SelectNodes('//d')
    $total = $nodes.Count
    if ($total -eq 0) { return $null }

    $times = New-Object 'double[]' $total
    $texts = New-Object 'string[]' $total
    $maxT = 0.0
    $i = 0
    foreach ($node in $nodes) {
        $p = [string]$node.GetAttribute('p')
        $t = 0.0
        if ($p) {
            $first = $p.Split(',')[0]
            [void][double]::TryParse($first, [ref]$t)
        }
        if ($t -lt 0) { $t = 0 }
        if ($t -gt $maxT) { $maxT = $t }
        $times[$i] = $t
        $texts[$i] = ([string]$node.InnerText).Trim()
        $i++
    }

    $useDuration = $Duration
    if ($useDuration -le 0) { $useDuration = [int][Math]::Ceiling($maxT) }
    if ($useDuration -le 0) { $useDuration = 1 }
    $buckets = [int][Math]::Ceiling([double]$useDuration / 60.0)
    if ($buckets -lt 1) { $buckets = 1 }

    # [int[]]::new, NOT New-Object 'int[]': PowerShell 5.1 serializes the New-Object
    # form as {"value":[...],"Count":N} instead of a plain JSON array.
    $perMinute = [int[]]::new($buckets)
    for ($i = 0; $i -lt $total; $i++) {
        $b = [int][Math]::Floor($times[$i] / 60.0)
        if ($b -lt 0) { $b = 0 }
        if ($b -ge $buckets) { $b = $buckets - 1 }
        $perMinute[$b] = $perMinute[$b] + 1
    }

    # hot: densest 10-second buckets, most frequent line as the representative
    $bucketMap = @{}
    for ($i = 0; $i -lt $total; $i++) {
        if (-not $texts[$i]) { continue }
        $key = [int][Math]::Floor($times[$i] / 10.0)
        if (-not $bucketMap.ContainsKey($key)) {
            $bucketMap[$key] = [pscustomobject]@{
                Start = $key * 10
                Count = 0
                Texts = @{}
            }
        }
        $entry = $bucketMap[$key]
        $entry.Count = $entry.Count + 1
        if ($entry.Texts.ContainsKey($texts[$i])) {
            $entry.Texts[$texts[$i]] = $entry.Texts[$texts[$i]] + 1
        }
        else {
            $entry.Texts[$texts[$i]] = 1
        }
    }
    $hot = New-Object System.Collections.ArrayList
    $sorted = @($bucketMap.Values | Sort-Object -Property Count -Descending | Select-Object -First 20)
    foreach ($entry in $sorted) {
        $bestText = ''
        $bestCount = 0
        foreach ($k in $entry.Texts.Keys) {
            if ($entry.Texts[$k] -gt $bestCount) { $bestCount = $entry.Texts[$k]; $bestText = $k }
        }
        [void]$hot.Add([ordered]@{ t = [int]$entry.Start; text = $bestText; count = [int]$entry.Count })
    }

    return [ordered]@{
        total      = [int]$total
        per_minute = $perMinute
        hot        = $hot.ToArray()
        duration   = [int]$useDuration
        duration_from_danmaku = ($Duration -le 0)
    }
}

# --- sheet --------------------------------------------------------------------

function Save-SheetJpg {
    param([string]$Source, [string]$Target)
    $ext = [System.IO.Path]::GetExtension($Source).ToLowerInvariant()
    if ($ext -eq '.jpg' -or $ext -eq '.jpeg') {
        $bytes = [System.IO.File]::ReadAllBytes($Source)
        [System.IO.File]::WriteAllBytes($Target, $bytes)
        return $true
    }
    if ($ext -eq '.png' -or $ext -eq '.bmp') {
        Add-Type -AssemblyName System.Drawing
        $img = [System.Drawing.Image]::FromFile($Source)
        try {
            $enc = [System.Drawing.Imaging.ImageCodecInfo]::GetImageEncoders() | Where-Object { $_.MimeType -eq 'image/jpeg' }
            $params = New-Object System.Drawing.Imaging.EncoderParameters(1)
            $params.Param[0] = New-Object System.Drawing.Imaging.EncoderParameter([System.Drawing.Imaging.Encoder]::Quality, [int64]88)
            $img.Save($Target, $enc, $params)
            return $true
        }
        finally { $img.Dispose() }
    }
    return $false
}

# --- staging scan -------------------------------------------------------------
# Recognized by extension and by the BV id inside the file name, because real
# downloaders embed the id ("some title [BV1xx411c7mD].mp4") in whatever folder.

function Get-StagingPlan {
    param([string]$Dir)
    $plan = @{}
    $files = @(Get-ChildItem -LiteralPath $Dir -Recurse -File -ErrorAction SilentlyContinue)
    foreach ($f in $files) {
        $bvid = Get-BvidFromName $f.Name
        if (-not $bvid) { continue }
        $ext = $f.Extension.ToLowerInvariant()
        $kind = ''
        if ($ext -eq '.srt' -or $ext -eq '.vtt' -or $ext -eq '.ass') { $kind = 'subtitle' }
        elseif ($ext -eq '.xml') { $kind = 'danmaku' }
        elseif ($ext -eq '.jpg' -or $ext -eq '.jpeg' -or $ext -eq '.png' -or $ext -eq '.bmp') { $kind = 'sheet' }
        else { continue }
        if (-not $plan.ContainsKey($bvid)) { $plan[$bvid] = @{} }
        if ($plan[$bvid].ContainsKey($kind)) {
            $old = $plan[$bvid][$kind]
            if ($f.LastWriteTimeUtc -gt $old.LastWriteTimeUtc) {
                Add-Warning ('two ' + $kind + ' files for ' + $bvid + '; using the newer one: ' + $f.Name + ' (ignored ' + $old.Name + ')')
                $plan[$bvid][$kind] = $f
            }
            else {
                Add-Warning ('two ' + $kind + ' files for ' + $bvid + '; keeping ' + $old.Name + ' (ignored ' + $f.Name + ')')
            }
        }
        else {
            $plan[$bvid][$kind] = $f
        }
    }
    return $plan
}

# --- write one bvid -----------------------------------------------------------

function Build-ContentFor {
    param([string]$Bvid, $Files)
    $item = Get-ArchiveItem $Bvid
    if ($null -eq $item) {
        Add-Problem ($Bvid + ': not found in the archive, so meta.json cannot be built (skipped)')
        return $null
    }
    $title = [string]$item.title
    $up = [string]$item.up
    $duration = 0
    if ($null -ne $item.duration) { $duration = [int]$item.duration }

    $target = Join-Path $script:ContentRoot $Bvid
    $written = New-Object System.Collections.ArrayList

    $meta = [ordered]@{
        schema      = 1
        bvid        = $Bvid
        title       = $title
        up          = $up
        duration    = $duration
        captured_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        source      = $script:WriterName
    }

    if ($DryRun) {
        [void]$written.Add('meta.json')
        if ($Files.ContainsKey('subtitle')) { [void]$written.Add('subtitle.txt') }
        if ($Files.ContainsKey('danmaku')) { [void]$written.Add('danmaku-summary.json') }
        if ($Files.ContainsKey('sheet')) { [void]$written.Add('sheet.jpg') }
        return [ordered]@{ bvid = $Bvid; title = $title; dir = $target; files = $written.ToArray(); dry_run = $true }
    }

    if (-not (Test-Path -LiteralPath $target)) {
        New-Item -ItemType Directory -Force -Path $target | Out-Null
    }

    Write-JsonFile -Path (Join-Path $target 'meta.json') -Object $meta
    [void]$written.Add('meta.json')

    if ($Files.ContainsKey('subtitle')) {
        $src = $Files['subtitle']
        $ext = $src.Extension.ToLowerInvariant()
        if ($ext -eq '.ass') { $lines = ConvertFrom-Ass $src.FullName }
        else { $lines = ConvertFrom-SrtLike $src.FullName }
        if (@($lines).Count -eq 0) {
            Add-Warning ($Bvid + ': subtitle file produced no cues, subtitle.txt not written (' + $src.Name + ')')
        }
        else {
            Write-Utf8File -Path (Join-Path $target 'subtitle.txt') -Text ((@($lines) -join "`r`n") + "`r`n")
            [void]$written.Add('subtitle.txt')
        }
    }

    if ($Files.ContainsKey('danmaku')) {
        try {
            $summary = ConvertFrom-DanmakuXml -Path $Files['danmaku'].FullName -Duration $duration
        }
        catch {
            Add-Problem ($Bvid + ': danmaku XML did not parse: ' + $_.Exception.Message)
            $summary = $null
        }
        if ($null -ne $summary) {
            $payload = [ordered]@{
                schema      = 1
                total       = $summary.total
                per_minute  = $summary.per_minute
                hot         = $summary.hot
                captured_at = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            }
            Write-JsonFile -Path (Join-Path $target 'danmaku-summary.json') -Object $payload
            [void]$written.Add('danmaku-summary.json')
            if ($summary.duration_from_danmaku) {
                Add-Warning ($Bvid + ': archive duration was 0, per_minute sized from the last danmaku instead')
            }
        }
    }

    if ($Files.ContainsKey('sheet')) {
        $ok = $false
        try { $ok = Save-SheetJpg -Source $Files['sheet'].FullName -Target (Join-Path $target 'sheet.jpg') }
        catch { Add-Problem ($Bvid + ': sheet conversion failed: ' + $_.Exception.Message) }
        if ($ok) { [void]$written.Add('sheet.jpg') }
        else { Add-Warning ($Bvid + ': unsupported image format, sheet.jpg not written (' + $Files['sheet'].Name + ')') }
    }

    return [ordered]@{ bvid = $Bvid; title = $title; dir = $target; files = $written.ToArray(); dry_run = $false }
}

# --- validate -----------------------------------------------------------------

function Invoke-ValidateLayer {
    if (-not (Test-Path -LiteralPath $script:ContentRoot)) {
        Write-Line ('content layer does not exist: ' + $script:ContentRoot + ' (nothing to validate)')
        return 0
    }
    $checked = 0
    $files = 0
    $bytes = [int64]0
    foreach ($dir in @(Get-ChildItem -LiteralPath $script:ContentRoot -Directory -ErrorAction SilentlyContinue)) {
        $checked++
        $name = $dir.Name
        if ($name -notmatch '^BV[0-9A-Za-z]{10}$') {
            Add-Problem ($name + ': folder name is not a BV id')
        }
        foreach ($f in @(Get-ChildItem -LiteralPath $dir.FullName -File -ErrorAction SilentlyContinue)) {
            $files++
            $bytes += [int64]$f.Length
        }

        $metaPath = Join-Path $dir.FullName 'meta.json'
        $duration = 0
        if (-not (Test-Path -LiteralPath $metaPath)) {
            Add-Problem ($name + ': meta.json is missing')
        }
        else {
            try {
                $meta = [System.IO.File]::ReadAllText($metaPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                if ([int]$meta.schema -ne 1) { Add-Problem ($name + ': meta.schema must be 1') }
                if ([string]$meta.bvid -ne $name) { Add-Problem ($name + ': meta.bvid does not match the folder name') }
                if (-not [string]$meta.title) { Add-Problem ($name + ': meta.title is empty') }
                if ($null -ne $meta.duration) { $duration = [int]$meta.duration }
                if ($duration -lt 0) { Add-Problem ($name + ': meta.duration is negative') }
                $stamp = [string]$meta.captured_at
                $parsed = [datetime]::MinValue
                $okStamp = [datetime]::TryParseExact($stamp, 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)
                if (-not $okStamp) { Add-Problem ($name + ': meta.captured_at is not yyyy-MM-dd HH:mm:ss') }
                if (-not [string]$meta.source) { Add-Problem ($name + ': meta.source is empty') }
            }
            catch { Add-Problem ($name + ': meta.json does not parse: ' + $_.Exception.Message) }
        }

        $subPath = Join-Path $dir.FullName 'subtitle.txt'
        if (Test-Path -LiteralPath $subPath) {
            try {
                $lines = [System.IO.File]::ReadAllLines($subPath, [System.Text.Encoding]::UTF8)
                $bad = 0
                foreach ($line in $lines) {
                    if (-not $line.Trim()) { continue }
                    if ($line -notmatch '^\[\d{2}:\d{2}:\d{2}\] \S') { $bad++ }
                }
                if ($bad -gt 0) { Add-Problem ($name + ': subtitle.txt has ' + $bad + ' line(s) not in "[HH:MM:SS] text" form') }
                if ($lines.Count -eq 0) { Add-Problem ($name + ': subtitle.txt is empty') }
            }
            catch { Add-Problem ($name + ': subtitle.txt is unreadable: ' + $_.Exception.Message) }
        }

        $danPath = Join-Path $dir.FullName 'danmaku-summary.json'
        if (Test-Path -LiteralPath $danPath) {
            try {
                $dan = [System.IO.File]::ReadAllText($danPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
                if ([int]$dan.schema -ne 1) { Add-Problem ($name + ': danmaku-summary.schema must be 1') }
                if ($null -eq $dan.total -or [int]$dan.total -lt 0) { Add-Problem ($name + ': danmaku-summary.total must be >= 0') }
                $pm = @($dan.per_minute)
                $expect = 1
                if ($duration -gt 0) { $expect = [int][Math]::Ceiling([double]$duration / 60.0) }
                if ($pm.Count -ne $expect) {
                    Add-Problem ($name + ': per_minute length is ' + $pm.Count + ', expected ' + $expect + ' for duration ' + $duration)
                }
                $sum = 0
                foreach ($v in $pm) { if ($null -ne $v) { $sum += [int]$v } }
                if ([int]$dan.total -ne $sum) { Add-Problem ($name + ': per_minute sums to ' + $sum + ' but total is ' + $dan.total) }
                $hot = @($dan.hot)
                if ($hot.Count -gt 20) { Add-Problem ($name + ': hot has ' + $hot.Count + ' entries, maximum is 20') }
                foreach ($h in $hot) {
                    if ($null -eq $h.t -or [int]$h.t -lt 0) { Add-Problem ($name + ': a hot entry has no usable t') }
                    if (-not [string]$h.text) { Add-Problem ($name + ': a hot entry has empty text') }
                }
            }
            catch { Add-Problem ($name + ': danmaku-summary.json does not parse: ' + $_.Exception.Message) }
        }

        $sheetPath = Join-Path $dir.FullName 'sheet.jpg'
        if (Test-Path -LiteralPath $sheetPath) {
            if (-not (Test-JpegBytes $sheetPath)) { Add-Problem ($name + ': sheet.jpg is not a JPEG (magic bytes)') }
        }

        $known = @('meta.json', 'subtitle.txt', 'danmaku-summary.json', 'sheet.jpg', 'notes.json')
        foreach ($f in @(Get-ChildItem -LiteralPath $dir.FullName -File -ErrorAction SilentlyContinue)) {
            if ($known -notcontains $f.Name) { Add-Warning ($name + ': unexpected file ' + $f.Name + ' (kept, not an error)') }
        }
    }

    Write-Line ('validated ' + $checked + ' item(s), ' + $files + ' file(s), ' + [math]::Round($bytes / 1MB, 2) + ' MB under ' + $script:ContentRoot)
    if ($script:Problems.Count -gt 0) {
        foreach ($p in $script:Problems) { Write-Line ('PROBLEM ' + $p) }
    }
    if ($script:Warnings.Count -gt 0) {
        foreach ($w in $script:Warnings) { Write-Line ('warning ' + $w) }
    }
    if ($Json) {
        $out = [ordered]@{
            schema   = 1
            ok       = ($script:Problems.Count -eq 0)
            root     = $script:ContentRoot
            items    = $checked
            files    = $files
            bytes    = $bytes
            problems = @($script:Problems)
            warnings = @($script:Warnings)
        }
        [Console]::Out.WriteLine(($out | ConvertTo-Json -Depth 6))
    }
    if ($script:Problems.Count -gt 0) { return 1 }
    return 0
}

# --- main ---------------------------------------------------------------------

if ($Validate) {
    exit (Invoke-ValidateLayer)
}

if (-not $Staging) {
    Stop-WithError 'nothing to do: pass -Staging <dir> or -Validate' 2
}
if (-not (Test-Path -LiteralPath $Staging)) {
    Stop-WithError ('staging folder not found: ' + $Staging) 2
}

$plan = Get-StagingPlan ([System.IO.Path]::GetFullPath($Staging))
if ($plan.Count -eq 0) {
    Stop-WithError ('no recognizable material in ' + $Staging + ' (need a BV id in the file name and .srt/.vtt/.ass/.xml/.jpg/.png)') 3
}

$results = New-Object System.Collections.ArrayList
$bvids = @($plan.Keys | Sort-Object)
foreach ($bvid in $bvids) {
    try {
        $r = Build-ContentFor -Bvid $bvid -Files $plan[$bvid]
        if ($null -ne $r) {
            [void]$results.Add($r)
            $parts = New-Object System.Collections.ArrayList
            [void]$parts.Add($bvid)
            [void]$parts.Add('->')
            [void]$parts.Add(($r.files -join ','))
            if ($DryRun) { Write-Line ('DRY  ' + ($parts -join ' ')) }
            else { Write-Line ('WRITE ' + ($parts -join ' ')) }
        }
    }
    catch {
        Add-Problem ($bvid + ': ' + $_.Exception.Message)
    }
}

$code = 0
if ($script:Problems.Count -gt 0) { $code = 4 }
if ($results.Count -eq 0 -and $script:Problems.Count -eq 0) { $code = 3 }

if ($script:Problems.Count -gt 0) {
    foreach ($p in $script:Problems) { Write-Line ('PROBLEM ' + $p) }
}
if ($script:Warnings.Count -gt 0) {
    foreach ($w in $script:Warnings) { Write-Line ('warning ' + $w) }
}

if ($Json) {
    $out = [ordered]@{
        schema   = 1
        ok       = ($script:Problems.Count -eq 0)
        root     = $script:ContentRoot
        dry_run  = [bool]$DryRun
        written  = $results.ToArray()
        problems = @($script:Problems)
        warnings = @($script:Warnings)
    }
    $out | ConvertTo-Json -Depth 8
}
else {
    Write-Line ('done: ' + $results.Count + ' item(s) under ' + $script:ContentRoot)
}
exit $code
