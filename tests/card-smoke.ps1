#requires -version 5.1
# Manual UI smoke harness: exercises lib\card.ps1 without starting the real tray.
# Not part of tests\run.ps1 (it opens real windows and needs an interactive desktop).
# Run in Windows PowerShell 5.1 STA:
#   powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -File tests\card-smoke.ps1 -Scenario logic
#   powershell.exe -STA -NoProfile -ExecutionPolicy Bypass -File tests\card-smoke.ps1 -Scenario show -Mode hover -Seconds 3 -Shot .tmp\card-hover.png
[CmdletBinding()]
param(
    [string]$Scenario = 'show',
    [ValidateSet('manual', 'hover', 'auto')][string]$Mode = 'manual',
    [int]$Seconds = 2,
    [string]$Shot = ''
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
if (-not ('HarnessWin' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class HarnessWin {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
}
'@
}
$Root = Split-Path -Parent $PSScriptRoot
$Cfg = [System.IO.File]::ReadAllText((Join-Path $Root 'config.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$DataRoot = [string]$Cfg.DataRoot
$LogDir = ''
$TxtFail = '上次失败'
$TxtUnknown = '还没有数据'
$PopupTitle = '数据速览'
$PopupEmpty = '还没有数据，先采集一次'
$PreviewSeconds = 1
$script:popup = $null; $script:popupUpdate = $null
$script:popupPinned = $false
$script:popupTimer = $null
$script:popupWasRunning = $null
$script:popupCloseAt = $null
$script:autoUnpinAt = $null
$script:popupCloseRect = $null
$script:jobs = @()
$script:popupJobCount = 0
$script:jobScanTick = 0
$script:cardMode = ''; $script:cardRegion = $null; $script:popupRoot = $null; $script:rotTimer = $null
$script:runAlive = $true
$script:popupSnap = $null; $script:nextRunText = ''; $script:popupShown = Get-Date
$script:hStatus = [pscustomobject]@{ state = 'ok'; mode = 'history'; started = ''; ended = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
$script:hJobs = @()
function Get-Status { return $script:hStatus }
function Write-AppLog { param($Cfg, $Root, $Level, $Message) if ($Level -eq 'error') { Write-Host ('[LOG ' + $Level + '] ' + $Message) } }
. (Join-Path $Root 'lib\card.ps1')
function Get-RunningJobs { return @($script:hJobs) }
function Get-ScheduledTask { return $null }

function Pump-Ms([int]$Ms) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $Ms) {
        [System.Windows.Forms.Application]::DoEvents()
        Start-Sleep -Milliseconds 25
    }
}
function Get-CardAlive { return [bool]($script:popup -and -not $script:popup.IsDisposed) }
function Save-CardShot([string]$Path) {
    if (-not (Get-CardAlive)) { throw 'no card to capture' }
    $f = $script:popup
    $bmp = New-Object System.Drawing.Bitmap([int]$f.Width, [int]$f.Height)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen([int]$f.Left, [int]$f.Top, 0, 0, (New-Object System.Drawing.Size([int]$f.Width, [int]$f.Height)))
    $g.Dispose()
    $full = if ([System.IO.Path]::IsPathRooted($Path)) { $Path } else { Join-Path $Root $Path }
    $bmp.Save($full, [System.Drawing.Imaging.ImageFormat]::Png)
    $bmp.Dispose()
    Write-Host ('shot saved: ' + $full)
}

if ($Scenario -eq 'measure') {
    Add-Type -AssemblyName PresentationFramework, WindowsBase, WindowsFormsIntegration
    $probe = New-PopupView
    $sz = New-Object System.Windows.Size -ArgumentList @([double]400, [double]::PositiveInfinity)
    $probe.Measure($sz)
    Write-Host ('desired width=' + $probe.DesiredSize.Width + ' height=' + $probe.DesiredSize.Height)
    exit 0
}
if ($Scenario -eq 'show') {
    if ($Mode -eq 'auto') {
        $script:hStatus = [pscustomobject]@{ state = 'running'; mode = 'history'; started = (Get-Date).AddSeconds(-65).ToString('yyyy-MM-dd HH:mm:ss'); ended = '' }
        $script:hJobs = @([pscustomobject]@{ Mode = 'history'; Started = (Get-Date).AddSeconds(-65); Pid = 999999 })
        $PreviewSeconds = 0
        Show-DataPopup -Auto
    } elseif ($Mode -eq 'hover') {
        Show-DataPopup -Hover
    } else {
        Show-DataPopup
    }
    Pump-Ms 500
    Write-Host ('mode=' + $script:cardMode + ' alive=' + (Get-CardAlive) + ' bounds=' + $(if (Get-CardAlive) { "$($script:popup.Left),$($script:popup.Top),$($script:popup.Width),$($script:popup.Height)" } else { '-' }) + ' timer=' + [bool]$script:popupTimer)
    if ($Shot) { Save-CardShot $Shot }
    Pump-Ms ([Math]::Max(1, $Seconds) * 1000)
    Close-BiliCard
    Pump-Ms 150
    Write-Host ('after close: alive=' + (Get-CardAlive) + ' mode=' + $script:cardMode + ' timer=' + [bool]$script:popupTimer + ' rot=' + [bool]$script:rotTimer)
    exit 0
}

if ($Scenario -eq 'logic') {
    $script:pass = 0; $script:fail = 0
    function Assert-True([bool]$Cond, [string]$Name) {
        if ($Cond) { $script:pass++; Write-Host ('PASS ' + $Name) }
        else { $script:fail++; Write-Host ('FAIL ' + $Name) }
    }
    function Reset-Card([string]$State = 'ok', [object[]]$Jobs = @()) {
        if (Get-CardAlive) { Close-BiliCard; Pump-Ms 150 }
        $script:hStatus = [pscustomobject]@{ state = $State; mode = 'history'; started = (Get-Date).AddSeconds(-65).ToString('yyyy-MM-dd HH:mm:ss'); ended = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
        $script:hJobs = @($Jobs)
        # Real tray: Update-Tray (every 5 s) assigns $script:jobs from Get-RunningJobs.
        $script:jobs = @($Jobs)
        $script:popupTimer = $null
        $script:popupCloseAt = $null
        $script:runAlive = $true
    }
    function New-Job([string]$M, [int]$AgoSec = 65) { return [pscustomobject]@{ Mode = $M; Started = (Get-Date).AddSeconds(-$AgoSec); Pid = 999999 } }
    function Get-ExStyle($F) { return [HarnessWin]::GetWindowLong($F.Handle, -20) }

    # ---- 1. manual basics ----
    Reset-Card
    Show-DataPopup
    Pump-Ms 260
    Assert-True (Get-CardAlive) 'manual: opens'
    Assert-True ($script:cardMode -eq 'manual') 'manual: mode=manual'
    Assert-True ($script:popup.GetType().Name -eq 'BiliCardForm') 'manual: uses BiliCardForm'
    Assert-True (-not $script:popup.NoActivate) 'manual: NoActivate=false'
    Assert-True (((Get-ExStyle $script:popup) -band 0x08000000) -eq 0) 'manual: WS_EX_NOACTIVATE absent'
    Assert-True ($script:popup.Height -eq 246) 'manual: base height 246 (footer visible)'
    Assert-True ($null -eq $script:popupTimer) 'manual idle: no job timer'
    $h1 = $script:popup.Handle
    Show-DataPopup
    Pump-Ms 180
    Assert-True (-not (Get-CardAlive)) 'manual: second click toggles closed'
    Assert-True ($script:cardMode -eq '' -and $null -eq $script:popupTimer -and $null -eq $script:rotTimer -and $null -eq $script:cardRegion) 'manual: close releases state/timers/region'

    # ---- 2. hover/auto coexistence + replacement ----
    Reset-Card
    Show-DataPopup -Hover
    Pump-Ms 260
    Assert-True (Get-CardAlive -and $script:cardMode -eq 'hover') 'hover: opens in hover mode'
    Assert-True ($script:popup.NoActivate) 'hover: NoActivate=true'
    Assert-True (((Get-ExStyle $script:popup) -band 0x08000000) -ne 0) 'hover: WS_EX_NOACTIVATE set'
    $hoverHandle = $script:popup.Handle
    Show-DataPopup -Auto
    Pump-Ms 120
    Assert-True ((Get-CardAlive) -and $script:cardMode -eq 'hover' -and $script:popup.Handle -eq $hoverHandle) 'auto: ignored while hover card open'
    Show-DataPopup
    Pump-Ms 260
    Assert-True ((Get-CardAlive) -and $script:cardMode -eq 'manual' -and $script:popup.Handle -ne $hoverHandle) 'manual: replaces hover card instead of being swallowed'
    Assert-True (-not $script:popup.NoActivate) 'manual after hover: interactive again'
    Show-DataPopup -Hover
    Pump-Ms 120
    Assert-True ((Get-CardAlive) -and $script:cardMode -eq 'manual') 'hover: ignored while manual card open'
    Show-DataPopup -Auto
    Pump-Ms 120
    Assert-True ((Get-CardAlive) -and $script:cardMode -eq 'manual') 'auto: ignored while manual card open'
    Close-BiliCard; Pump-Ms 150

    # ---- 3. auto lifecycle with jobs, resize, grace close, no focus steal ----
    $dummy = New-Object System.Windows.Forms.Form
    $dummy.FormBorderStyle = 'None'; $dummy.ShowInTaskbar = $false; $dummy.StartPosition = 'Manual'
    $dummy.Left = 40; $dummy.Top = 40; $dummy.Width = 200; $dummy.Height = 80; $dummy.TopMost = $true
    $dummy.Show(); $dummy.Activate(); Pump-Ms 250
    $fgBefore = [HarnessWin]::GetForegroundWindow()
    Reset-Card 'running' @((New-Job 'history'))
    # reset keeps dummy foreground; do not activate card for auto
    Show-DataPopup -Auto
    Pump-Ms 350
    Assert-True (Get-CardAlive -and $script:cardMode -eq 'auto') 'auto: opens for running job'
    Assert-True ($script:popup.NoActivate) 'auto: NoActivate=true'
    Assert-True (((Get-ExStyle $script:popup) -band 0x08000000) -ne 0) 'auto: WS_EX_NOACTIVATE set'
    Assert-True ($null -ne $script:popupTimer) 'auto: job timer started'
    $fgAfter = [HarnessWin]::GetForegroundWindow()
    Assert-True ($fgAfter -ne $script:popup.Handle) 'auto: card is not foreground window'
    if ($fgBefore -eq $dummy.Handle) { Assert-True ($fgAfter -eq $dummy.Handle) 'auto: dummy foreground stays foreground (no focus steal)' } else { Write-Host ('INFO foreground before/after: ' + $fgBefore + ' / ' + $fgAfter + ' dummy=' + $dummy.Handle) }
    $bottom0 = $script:popup.Top + $script:popup.Height
    Pump-Ms 3200
    Assert-True ((Get-CardAlive) -and $script:cardMode -eq 'auto') 'auto: still open while job keeps running (>3s)'
    $script:hJobs = @((New-Job 'history'), (New-Job 'dynamic', 20))
    $script:jobs = @($script:hJobs)
    Pump-Ms 1800
    Assert-True ($script:popup.Height -eq 284) 'auto: grows to 284 for 2 jobs'
    Assert-True ([Math]::Abs(($script:popup.Top + $script:popup.Height) - $bottom0) -le 1) 'auto: bottom edge anchored on grow'
    $script:hJobs = @((New-Job 'history'))
    $script:jobs = @($script:hJobs)
    Pump-Ms 1800
    Assert-True ($script:popup.Height -eq 246) 'auto: shrinks back to 246 for 1 job'
    $script:hJobs = @()
    $script:jobs = @()
    $script:hStatus = [pscustomobject]@{ state = 'ok'; mode = 'history'; started = (Get-Date).AddSeconds(-65).ToString('yyyy-MM-dd HH:mm:ss'); ended = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
    Pump-Ms 1600
    Assert-True (Get-CardAlive) 'auto: stays during 4s grace after job ends'
    Pump-Ms 4200
    Assert-True (-not (Get-CardAlive)) 'auto: closes after grace period'
    Assert-True ($script:cardMode -eq '' -and $null -eq $script:popupTimer -and $null -eq $script:rotTimer) 'auto: timers released after auto close'

    # auto opened when job already ended before first tick
    Reset-Card 'ok' @()
    Show-DataPopup -Auto
    Pump-Ms 400
    Assert-True (Get-CardAlive -and $null -ne $script:popupTimer) 'auto stale-open: card opens and timer runs'
    Pump-Ms 6500
    Assert-True (-not (Get-CardAlive)) 'auto stale-open: cannot stick forever; closes after grace'

    # ---- 3b. stale 'running' in status.json without a live process must not stick the auto card ----
    Reset-Card 'running' @()
    $script:runAlive = $false
    Show-DataPopup -Auto
    Pump-Ms 400
    Assert-True (Get-CardAlive -and $null -ne $script:popupTimer) 'auto stale status: opens with timer'
    Pump-Ms 6500
    Assert-True (-not (Get-CardAlive)) 'auto stale status: closes after grace once runAlive=false'
    $script:runAlive = $true

    # ---- 4. manual during running job: stops timer when job ends, never auto-closes ----
    Reset-Card 'running' @((New-Job 'backup'))
    Show-DataPopup
    Pump-Ms 300
    Assert-True (Get-CardAlive -and $script:cardMode -eq 'manual') 'manual while running: opens manual'
    Assert-True ($null -ne $script:popupTimer) 'manual while running: timer started'
    $script:hJobs = @()
    $script:jobs = @()
    $script:hStatus = [pscustomobject]@{ state = 'ok'; mode = 'backup'; started = (Get-Date).AddSeconds(-65).ToString('yyyy-MM-dd HH:mm:ss'); ended = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
    Pump-Ms 3500
    Assert-True ((Get-CardAlive) -and $script:cardMode -eq 'manual') 'manual: stays open after job ends'
    Assert-True ($null -eq $script:popupTimer) 'manual: job timer stops when job ends'
    # a new job starts while manual card is open -> Update-Tray path restarts timer
    $script:hStatus.state = 'running'; $script:hJobs = @((New-Job 'fav', 5)); $script:jobs = @($script:hJobs)
    Start-PopupTimer
    Pump-Ms 1300
    Assert-True ((Get-CardAlive) -and $script:cardMode -eq 'manual' -and $null -ne $script:popupTimer) 'manual: timer restarted for next job'
    Close-BiliCard; Pump-Ms 160
    Assert-True (-not (Get-CardAlive) -and $null -eq $script:popupTimer -and $null -eq $script:rotTimer) 'manual cleanup after running: timers released'

    # ---- 5. manual click-away closes; auto does not ----
    Reset-Card 'ok' @()
    Show-DataPopup
    Pump-Ms 400
    $dummy.Activate(); [void][HarnessWin]::SetForegroundWindow($dummy.Handle); Pump-Ms 500
    $fg = [HarnessWin]::GetForegroundWindow()
    if ($fg -eq $dummy.Handle) { Assert-True (-not (Get-CardAlive)) 'manual: deactivate closes after real focus change' }
    else { Write-Host ('INFO deactivate test skipped: dummy foreground=' + $fg + ' dummy=' + $dummy.Handle) }
    if (Get-CardAlive) { Close-BiliCard; Pump-Ms 150 }
    # auto with running job, activate dummy, must survive deactivate
    Reset-Card 'running' @((New-Job 'history'))
    Show-DataPopup -Auto
    Pump-Ms 400
    $autoHandle = $script:popup.Handle
    $dummy.Activate(); [void][HarnessWin]::SetForegroundWindow($dummy.Handle); Pump-Ms 700
    Assert-True ((Get-CardAlive) -and $script:cardMode -eq 'auto' -and $script:popup.Handle -eq $autoHandle) 'auto: survives other window taking foreground'
    $dummy.Close(); $dummy.Dispose()
    Close-BiliCard; Pump-Ms 150

    Write-Host ("RESULT passed=$($script:pass) failed=$($script:fail)")
    if ($script:fail -gt 0) { exit 1 }
    exit 0
}

Write-Host 'unknown scenario'
exit 2
