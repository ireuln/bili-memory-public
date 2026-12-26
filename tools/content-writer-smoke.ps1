#requires -version 5.1
<#
  content-writer-smoke.ps1 - end-to-end test for content-write.ps1 on a scratch root.

  Real metadata, synthetic material: the bvids come from your actual archive (so
  meta.json is built through the real query.ps1 path), while subtitles, danmaku
  and the sheet image are generated fixtures. Nothing is written into the real
  archive - every run uses -DataRoot <temp>, and the last check asserts that the
  real <DataRoot>\content still does not exist.

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\smoke.ps1

  Exit codes: 0 all passed, 1 one or more failed.

  ASCII-only: the Chinese test text is built from code points.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)
try {
    [Console]::OutputEncoding = $script:Utf8
    $OutputEncoding = $script:Utf8
}
catch { }

$script:Pass = 0
$script:Fail = 0
$script:Failures = New-Object System.Collections.ArrayList

function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    if ($Ok) {
        $script:Pass++
        Write-Host ('  PASS  ' + $Name)
    }
    else {
        $script:Fail++
        if (-not $Detail) { $Detail = 'assertion failed' }
        [void]$script:Failures.Add($Name + ' :: ' + $Detail)
        Write-Host ('  FAIL  ' + $Name + '  [' + $Detail + ']')
    }
}

$script:Dir = Split-Path -Parent $PSCommandPath
$PsExe = 'powershell.exe'

$BiliRoot = Split-Path -Parent $script:Dir
$Writer = Join-Path $BiliRoot 'scripts\ext\content-write.ps1'
$Query = Join-Path $BiliRoot 'scripts\query.ps1'
if (-not (Test-Path -LiteralPath $Query)) {
    Write-Host ('ERROR: query.ps1 not found above this script: ' + $BiliRoot)
    exit 1
}
if (-not (Test-Path -LiteralPath $Writer)) {
    Write-Host ('ERROR: content-write.ps1 not found in the repo root: ' + $BiliRoot)
    exit 1
}
$repoCfg = [System.IO.File]::ReadAllText((Join-Path $BiliRoot 'config.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$RealDataRoot = [string]$repoCfg.DataRoot

$cn = ([char]0x5F39).ToString() + ([char]0x5E55).ToString()          # used inside danmaku lines
$sub = ([char]0x4E2D).ToString() + ([char]0x5B57).ToString()          # used inside subtitle cues

function Invoke-QueryJson {
    param([string[]]$ArgList)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $PsExe
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $Query + '" ' + ($ArgList -join ' ')
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.StandardOutputEncoding = $script:Utf8
    $p = [System.Diagnostics.Process]::Start($psi)
    try { $p.StandardInput.Close() } catch { }
    $outText = $p.StandardOutput.ReadToEnd()
    [void]$p.WaitForExit(60000)
    $code = -1
    if ($p.HasExited) { $code = $p.ExitCode }
    $p.Dispose()
    if ($code -ne 0) { throw ('query.ps1 exit ' + $code + ': ' + $outText) }
    return ($outText | ConvertFrom-Json)
}

$root = Join-Path $env:TEMP ('content-writer-smoke-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$staging = Join-Path $root 'staging'
New-Item -ItemType Directory -Force -Path $staging | Out-Null

try {
    # ---------------------------------------------------------------- fixtures
    Write-Host '[1/8] read three real bvids from the archive and build fixtures'
    # The same bvid repeats across days, so take the first three DISTINCT videos.
    $envl = Invoke-QueryJson @('-Source', 'history', '-Limit', '200', '-Json')
    $seen = @{}
    $items = @()
    foreach ($it in @($envl.items)) {
        if ($items.Count -ge 3) { break }
        $b = [string]$it.bvid
        if ($b -notmatch '^BV[0-9A-Za-z]{10}$') { continue }
        if ($seen.ContainsKey($b)) { continue }
        $seen[$b] = 1
        $items += $it
    }
    Check 'got three distinct archive items' ($items.Count -eq 3) ([string]$items.Count)
    if ($items.Count -lt 3) { throw 'not enough distinct history rows to test with' }

    $bv1 = [string]$items[0].bvid
    $bv2 = [string]$items[1].bvid
    $bv3 = [string]$items[2].bvid
    $dur1 = [int]$items[0].duration
    Write-Host ('  bvids: ' + $bv1 + ' (' + $dur1 + 's), ' + $bv2 + ', ' + $bv3)

    $srt = @(
        '1'
        '00:00:01,000 --> 00:00:03,500'
        ($sub + ' one')
        ''
        '2'
        '00:00:30,250 --> 00:00:33,000'
        ($sub + ' two')
        ''
        '3'
        '00:01:00,000 --> 00:01:02,000'
        ($sub + ' three')
        ''
    ) -join "`r`n"
    [System.IO.File]::WriteAllText((Join-Path $staging ('sample [' + $bv1 + '].srt')), $srt, $script:Utf8)

    $ass = @(
        '[Script Info]'
        'ScriptType: v4.00+'
        '[Events]'
        'Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text'
        ('Dialogue: 0,0:00:05.00,0:00:07.00,Default,,0,0,0,,' + $sub + ' ass one')
        ('Dialogue: 0,0:00:40.00,0:00:42.00,Default,,0,0,0,,{\b1}' + $sub + ' ass two{\r}')
        ''
    ) -join "`r`n"
    [System.IO.File]::WriteAllText((Join-Path $staging ('sample [' + $bv2 + '].ass')), $ass, $script:Utf8)

    $vtt = @(
        'WEBVTT'
        ''
        '00:00:02.000 --> 00:00:04.000'
        ($sub + ' vtt one')
        ''
        '00:00:20.000 --> 00:00:22.000'
        ($sub + ' vtt two')
        ''
    ) -join "`r`n"
    [System.IO.File]::WriteAllText((Join-Path $staging ('sample [' + $bv3 + '].vtt')), $vtt, $script:Utf8)

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<?xml version="1.0" encoding="UTF-8"?><i><chatserver>chat.bilibili.com</chatserver><chatid>1</chatid><mission>0</mission><maxlimit>1000</maxlimit>')
    for ($i = 0; $i -lt 240; $i++) {
        $t = [double]($i * 2.5)
        [void]$sb.Append('<d p="' + $t.ToString([System.Globalization.CultureInfo]::InvariantCulture) + ',1,25,16777215,0,0,0,0">' + $cn + [string]$i + '</d>')
    }
    [void]$sb.Append('</i>')
    [System.IO.File]::WriteAllText((Join-Path $staging ('danmaku [' + $bv1 + '].xml')), $sb.ToString(), $script:Utf8)

    Add-Type -AssemblyName System.Drawing
    $bmp = New-Object System.Drawing.Bitmap 320, 180, ([System.Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.Clear([System.Drawing.Color]::FromArgb(30, 34, 44))
    $pen = New-Object System.Drawing.Pen ([System.Drawing.Color]::FromArgb(251, 114, 153)), 4
    $g.DrawRectangle($pen, 10, 10, 300, 160)
    $pen.Dispose()
    $g.Dispose()
    $bmp.Save((Join-Path $staging ('sheet [' + $bv1 + '].png')), [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()

    [System.IO.File]::WriteAllText((Join-Path $staging 'notes-ignore.txt'), 'no bv id here', $script:Utf8)

    # ----------------------------------------------------------------- dry run
    Write-Host '[2/8] dry run writes nothing'
    $out = & $PsExe -NoProfile -ExecutionPolicy Bypass -File $Writer -Staging $staging -DataRoot $root -BiliRoot $BiliRoot -DryRun -Json 2>&1
    $dryCode = $LASTEXITCODE
    $dryObj = $null
    try { $dryObj = ($out -join "`n") | ConvertFrom-Json } catch { }
    Check 'dry run exit 0' ($dryCode -eq 0) ([string]$dryCode + ' :: ' + ($out -join ' '))
    Check 'dry run planned three items' ($dryObj -and @($dryObj.written).Count -eq 3) ([string]@($dryObj.written).Count)
    Check 'dry run created no content folder' (-not (Test-Path (Join-Path $root 'content')))

    # ------------------------------------------------------------------ real run
    Write-Host '[3/8] real run'
    $out = & $PsExe -NoProfile -ExecutionPolicy Bypass -File $Writer -Staging $staging -DataRoot $root -BiliRoot $BiliRoot -Json 2>&1
    $code = $LASTEXITCODE
    Check 'run exit 0' ($code -eq 0) ([string]$code + ' :: ' + ($out -join ' '))
    $content = Join-Path $root 'content'
    Check 'content root created' (Test-Path $content)
    foreach ($bv in @($bv1, $bv2, $bv3)) {
        Check ('folder written for ' + $bv) (Test-Path (Join-Path $content $bv))
    }

    # ----------------------------------------------------------------- inspect
    Write-Host '[4/8] inspect meta.json and subtitle.txt'
    $bvs = @($bv1, $bv2, $bv3)
    for ($k = 0; $k -lt 3; $k++) {
        $bv = $bvs[$k]
        $dir = Join-Path $content $bv
        $metaPath = Join-Path $dir 'meta.json'
        $meta = $null
        if (Test-Path $metaPath) { $meta = [System.IO.File]::ReadAllText($metaPath, $script:Utf8) | ConvertFrom-Json }
        Check ($bv + ' meta.bvid matches the folder') ($meta -and [string]$meta.bvid -eq $bv)
        Check ($bv + ' meta.duration matches the archive') ($meta -and [int]$meta.duration -eq [int]$items[$k].duration) $(if ($meta) { [string]$meta.duration } else { 'no meta' })
        Check ($bv + ' meta.source names the writer') ($meta -and [string]$meta.source -eq 'content-write.ps1')
        Check ($bv + ' meta.title is not empty') ($meta -and [string]$meta.title -ne '')

        $subPath = Join-Path $dir 'subtitle.txt'
        Check ($bv + ' subtitle.txt exists') (Test-Path $subPath)
        if (Test-Path $subPath) {
            $lines = @([System.IO.File]::ReadAllLines($subPath, [System.Text.Encoding]::UTF8) | Where-Object { $_.Trim() })
            $bad = @($lines | Where-Object { $_ -notmatch '^\[\d{2}:\d{2}:\d{2}\] \S' })
            Check ($bv + ' subtitle lines are [HH:MM:SS] text') ($bad.Count -eq 0) (($bad | Select-Object -First 2) -join ' / ')
            Check ($bv + ' subtitle has cues') ($lines.Count -ge 2) ([string]$lines.Count)
            Check ($bv + ' subtitle kept the CJK text') (($lines -join '') -like ('*' + $sub + '*'))
        }
    }

    Write-Host '[5/8] inspect danmaku-summary.json and sheet.jpg'
    $danPath = Join-Path (Join-Path $content $bv1) 'danmaku-summary.json'
    $dan = $null
    if (Test-Path $danPath) { $dan = [System.IO.File]::ReadAllText($danPath, $script:Utf8) | ConvertFrom-Json }
    Check 'danmaku-summary exists where material was supplied' ($null -ne $dan)
    if ($dan) {
        $pm = @($dan.per_minute)
        $expect = [int][Math]::Ceiling([double]$dur1 / 60.0)
        Check 'per_minute length is ceil(duration/60)' ($pm.Count -eq $expect) ([string]$pm.Count + ' vs ' + [string]$expect)
        Check 'total is 240' ([int]$dan.total -eq 240) ([string]$dan.total)
        $sum = 0
        foreach ($v in $pm) { $sum += [int]$v }
        Check 'per_minute sums to total' ($sum -eq 240) ([string]$sum)
        $hotArr = @($dan.hot)
        Check 'hot has at most 20 entries' ($hotArr.Count -le 20 -and $hotArr.Count -gt 0) ([string]$hotArr.Count)
        Check 'hot entries carry t and text' ($hotArr.Count -gt 0 -and $null -ne $hotArr[0].t -and [string]$hotArr[0].text -ne '')
        Check 'no danmaku-summary where no xml was supplied' (-not (Test-Path (Join-Path (Join-Path $content $bv2) 'danmaku-summary.json')))
    }

    $sheetPath = Join-Path (Join-Path $content $bv1) 'sheet.jpg'
    Check 'sheet.jpg exists' (Test-Path $sheetPath)
    if (Test-Path $sheetPath) {
        $bytes = [System.IO.File]::ReadAllBytes($sheetPath)
        Check 'PNG was converted to real JPEG' ($bytes.Length -gt 100 -and $bytes[0] -eq 0xFF -and $bytes[1] -eq 0xD8 -and $bytes[2] -eq 0xFF)
    }

    # --------------------------------------------------------- notes + rerun
    Write-Host '[6/8] notes.json survives and the second run is idempotent'
    $notesPath = Join-Path (Join-Path $content $bv1) 'notes.json'
    $notesText = '{"schema":1,"score":null,"summary":"hand written","watched_at":"2026-10-28 12:00:00","by":"human"}'
    [System.IO.File]::WriteAllText($notesPath, $notesText, $script:Utf8)
    $pmBefore = (@($dan.per_minute) -join ',')
    $out = & $PsExe -NoProfile -ExecutionPolicy Bypass -File $Writer -Staging $staging -DataRoot $root -BiliRoot $BiliRoot -Json 2>&1
    $code2 = $LASTEXITCODE
    Check 'second run exit 0' ($code2 -eq 0) ([string]$code2)
    Check 'notes.json still exists' (Test-Path $notesPath)
    Check 'notes.json content unchanged' ([System.IO.File]::ReadAllText($notesPath, $script:Utf8) -eq $notesText)
    $dan2 = [System.IO.File]::ReadAllText($danPath, $script:Utf8) | ConvertFrom-Json
    Check 'per_minute stable across runs' ((@($dan2.per_minute) -join ',') -eq $pmBefore)

    # --------------------------------------------------------------- validate
    Write-Host '[7/8] validate: a good layer passes, broken ones fail'
    $vGood = & $PsExe -NoProfile -ExecutionPolicy Bypass -File $Writer -Validate -DataRoot $root -BiliRoot $BiliRoot 2>&1
    Check 'validate accepts the written layer' ($LASTEXITCODE -eq 0) (($vGood -join ' ') -replace "`r?`n", ' | ')

    $badRoot = Join-Path $root 'bad'
    New-Item -ItemType Directory -Force -Path $badRoot | Out-Null
    Copy-Item (Join-Path $root 'content') (Join-Path $badRoot 'content') -Recurse -Force
    $badDan = Join-Path (Join-Path (Join-Path $badRoot 'content') $bv1) 'danmaku-summary.json'
    $broken = [System.IO.File]::ReadAllText($badDan, $script:Utf8) | ConvertFrom-Json
    $broken.per_minute = @(1, 2, 3)
    $broken.total = 3
    [System.IO.File]::WriteAllText($badDan, ($broken | ConvertTo-Json -Depth 6), $script:Utf8)
    $vBad = & $PsExe -NoProfile -ExecutionPolicy Bypass -File $Writer -Validate -DataRoot $badRoot -BiliRoot $BiliRoot 2>&1
    $vBadText = ($vBad -join ' ')
    Check 'validate rejects a wrong per_minute length' ($LASTEXITCODE -eq 1) ([string]$LASTEXITCODE)
    Check 'validate names the offending field' ($vBadText -like '*per_minute length*')

    $nameBad = Join-Path $badRoot 'content'
    $notBv = Join-Path $nameBad 'notabvid'
    New-Item -ItemType Directory -Force -Path $notBv | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $notBv 'meta.json'), '{"schema":1,"bvid":"notabvid","title":"x","up":"y","duration":1,"captured_at":"2026-10-28 12:00:00","source":"t"}', $script:Utf8)
    $vName = & $PsExe -NoProfile -ExecutionPolicy Bypass -File $Writer -Validate -DataRoot $badRoot -BiliRoot $BiliRoot 2>&1
    Check 'validate rejects a folder that is not a BV id' (($vName -join ' ') -like '*not a BV id*')

    # ------------------------------------------------------------ real archive
    Write-Host '[8/8] the real archive stayed untouched'
    $realContent = Join-Path $RealDataRoot 'content'
    Check 'real <DataRoot>\content still does not exist' (-not (Test-Path $realContent)) $realContent
}
finally {
    if (Test-Path -LiteralPath $root) { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
}

Write-Host ''
if ($script:Fail -eq 0) {
    Write-Host ('OK: ' + $script:Pass + ' checks passed.')
    exit 0
}
Write-Host ('FAILED: ' + $script:Fail + ' of ' + ($script:Pass + $script:Fail) + ' checks failed.')
foreach ($f in $script:Failures) { Write-Host ('  - ' + $f) }
exit 1
