# GUI smoke for the tray app: temp DataRoot, launch via powershell.exe 5.1,
# verify window appears, single-instance mutex, clean exit, files touched.
# ASCII-only on purpose: the product targets PS 5.1.
#
#   -MutexSuffix abc   rename the mutex so this run can sit beside a live tray
#                      (values starting with '-' bind fine: -MutexSuffix -abc)
#   Beware: "-MutexSuffix=-abc" is NOT supported by PowerShell's -File binder;
#   it silently binds an empty string, which defeats the isolation. Use a space.
[CmdletBinding()]
param(
    [string]$Repo = '',
    [int]$PreviewSeconds = 12,
    [string]$MutexSuffix = ''
)

$ErrorActionPreference = 'Stop'
# $PSCommandPath is still empty while PS 5.1 evaluates param defaults, so the
# repo root has to be resolved after the param block.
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
if (-not $Repo) { $Repo = $Root }

# Nothing but [A-Za-z0-9_] may reach the mutex name; a suffix that sanitises to
# nothing means the isolation silently did not happen, so refuse instead.
if ($MutexSuffix) {
    $safeSuffix = ($MutexSuffix -replace '[^A-Za-z0-9_]', '')
    if (-not $safeSuffix) {
        Write-Host ("-MutexSuffix '" + $MutexSuffix + "' has no usable characters; use something like -MutexSuffix t1") -ForegroundColor Red
        exit 2
    }
    $MutexSuffix = $safeSuffix
}

# An un-suffixed run shares the mutex with a live tray and then the
# single-instance probe proves nothing. Say so instead of passing quietly.
if (-not $MutexSuffix) {
    $liveTray = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
                  Where-Object { $_.CommandLine -and $_.CommandLine -like '*tray.ps1*' -and $_.CommandLine -notlike '*bili-gui-smoke-*' })
    if ($liveTray.Count -gt 0) {
        $pids = ($liveTray | ForEach-Object { $_.ProcessId }) -join ','
        Write-Host ('warning: a live tray (pid ' + $pids + ') holds the mutex; add -MutexSuffix <tag> for a meaningful run') -ForegroundColor Yellow
    }
}
$stamp = Get-Date -Format 'HHmmss'
$t = Join-Path $env:TEMP ("bili-gui-smoke-" + $stamp)
New-Item -ItemType Directory -Path $t -Force | Out-Null
Write-Host "[1/6] staging repo -> $t"

# --- stage only what the tray needs (no .git, no login state, no dist) ----
Get-ChildItem $Repo -File | Where-Object { $_.Extension -in '.cmd', '.exe' } |
    Copy-Item -Destination $t -Force
foreach ($d in 'scripts', 'share', 'assets', 'lib', 'lang', 'tools') {
    $sd = Join-Path $Repo $d
    if (Test-Path $sd) { Copy-Item $sd (Join-Path $t $d) -Recurse -Force }
}

# Optional: sidestep the live tray's mutex so the smoke can run beside it.
if ($MutexSuffix) {
    $tp = Join-Path $t 'scripts\tray.ps1'
    $txt = Get-Content $tp -Raw -Encoding UTF8
    $txt = $txt.Replace("'Local\BiliMemoryTray'", "'Local\BiliMemoryTray$MutexSuffix'")
    # Keep the BOM: PS 5.1 parses a BOM-less UTF-8 script as ANSI/GBK.
    [System.IO.File]::WriteAllText($tp, $txt, (New-Object System.Text.UTF8Encoding($true)))
    Write-Host "    mutex renamed with suffix $MutexSuffix"
}

# --- temp config: same shape, different roots ------------------------------
$cfgPath = Join-Path $t 'config.json'
$cfg = Get-Content (Join-Path $Repo 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$data = Join-Path $t 'data'
$cfg.DataRoot = $data
$cfg.ColdBackup = (Join-Path $t 'cold')
$cfg.OneDrive = (Join-Path $t 'onedrive')
$cfg.LogLevel = 'debug'
$cfg | ConvertTo-Json -Depth 10 | Set-Content -Path $cfgPath -Encoding UTF8

$dirHistory = Join-Path $data $cfg.Dirs.History
$dirFav = Join-Path $data $cfg.Dirs.Fav
$dirLog = Join-Path $data $cfg.Dirs.Log
foreach ($d in $dirHistory, $dirFav, $dirLog) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

# --- synthetic rows so the settings page has something to render ----------
$watch = @(
    '{"view_at":1793000000,"bvid":"BV1SmokeTest1","aid":1,"title":"smoke video one","author":"smoke up","author_mid":1001,"tag":"test","duration":600,"progress":300,"is_finish":0,"videos":1,"business":"archive"}',
    '{"view_at":1793010000,"bvid":"BV1SmokeTest2","aid":2,"title":"smoke video two","author":"smoke up two","author_mid":1002,"tag":"test","duration":900,"progress":900,"is_finish":1,"videos":1,"business":"archive"}'
)
Set-Content -Path (Join-Path $dirHistory '2026-10.jsonl') -Value $watch -Encoding UTF8
$fav = @(
    '{"folder_id":1,"folder":"smoke","bvid":"BV1SmokeFav1","aid":11,"type":2,"title":"smoke fav one","upper":"smoke up","upper_mid":1001,"duration":300,"pubtime":1790000000,"fav_time":1793000000,"attr":0,"invalid":false}'
)
Set-Content -Path (Join-Path $dirFav 'collected.jsonl') -Value $fav -Encoding UTF8

$status = @{ mode = 'history'; state = 'ok'; attempt = 1; exit = 0; started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); message = 'ok'; log = '' }
($status | ConvertTo-Json -Depth 4) | Set-Content -Path (Join-Path $t 'status.json') -Encoding UTF8

# --- snapshot --------------------------------------------------------------
function Snapshot([string]$root) {
    $h = @{}
    if (Test-Path $root) {
        Get-ChildItem $root -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
            $rel = $_.FullName.Substring($root.Length).TrimStart('\')
            $h[$rel] = (Get-FileHash $_.FullName -Algorithm SHA256).Hash
        }
    }
    return $h
}
$before = Snapshot $t

Write-Host "[2/6] launching tray (powershell.exe 5.1)"
$ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$tray = Join-Path $t 'scripts\tray.ps1'
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$p1 = Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tray, '-PopupPreview', '-PreviewSeconds', "$PreviewSeconds") -PassThru
Start-Sleep -Seconds 5

Write-Host "[3/6] probing window + second instance"
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$condPid = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $p1.Id)
$wins = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $condPid))
$winInfo = $wins | ForEach-Object { try { "{0} [{1}]" -f $_.Current.Name, $_.Current.ControlType.ProgrammaticName } catch { '?' } }

$sw2 = [System.Diagnostics.Stopwatch]::StartNew()
$p2 = Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tray, '-PopupPreview', '-PreviewSeconds', '2') -PassThru
$p2.WaitForExit(8000) | Out-Null
$sw2.Stop()
$secondExited = $p2.HasExited
$secondCode = if ($secondExited) { $p2.ExitCode } else { $null }
if (-not $secondExited) { try { $p2.Kill() } catch { } }

Write-Host "[4/6] waiting for first instance to finish"
$done = $p1.WaitForExit(($PreviewSeconds + 25) * 1000)
$sw.Stop()
$firstCode = if ($done) { $p1.ExitCode } else { $null }
if (-not $done) { try { $p1.Kill() } catch { } }

Write-Host "[5/6] diffing files"
$after = Snapshot $t
$changed = @()
foreach ($k in $after.Keys) { if (-not $before.ContainsKey($k) -or $before[$k] -ne $after[$k]) { $changed += $k } }
foreach ($k in $before.Keys) { if (-not $after.ContainsKey($k)) { $changed += "DELETED:$k" } }
$touchedOutsideLog = $changed | Where-Object { $_ -notmatch '^data\\' + [regex]::Escape($cfg.Dirs.Log) }

$stray = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -like "*$tray*" })

Write-Host "[6/6] result"
$res = [pscustomobject]@{
    temp            = $t
    windows         = ($winInfo -join ' | ')
    firstExit       = $firstCode
    firstSeconds    = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    secondExited    = $secondExited
    secondExit      = $secondCode
    secondSeconds   = [math]::Round($sw2.Elapsed.TotalSeconds, 1)
    changedFiles    = $changed.Count
    outsideLog      = ($touchedOutsideLog -join ', ')
    strayProcs      = $stray.Count
}
$res | Format-List | Out-String
Write-Host "--- log tail ---"
$logDir = $dirLog
if (Test-Path $logDir) {
    $lf = Get-ChildItem $logDir -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($lf) { Get-Content $lf.FullName -Tail 15 }
}
