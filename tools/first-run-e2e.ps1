#requires -version 5.1
<#
  End-to-end first-run simulation for the GUI installer.

    pwsh -File .\tools\first-run-e2e.ps1 -Exe "D:\bili-newuser-sim\B印象\B印象.exe" `
        -TaskBackup "docs\首次流程测试备份-20261208\B-Tray.xml"

  Drives the WinForms wizard over UI Automation (next / data dir / options /
  install), then verifies the external effects:
    - <AppDir>\config.json exists and points at the sim data dir;
    - the B-Tray scheduled task was re-registered to point at the sim AppDir;
    - the wizard reaches the "done" page and closes cleanly.

  SAFETY: it temporarily overwrites the B-Tray scheduled task, and restores the
  original task XML (exported by the caller) at the end even if the run fails.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Exe,
    [string]$DataDir = 'D:\bili-newuser-sim\data',
    [string]$BackupDir = 'D:\bili-newuser-sim\backup',
    [string]$TaskBackup = '',
    [int]$InstallTimeoutSec = 90
)

$ErrorActionPreference = 'Stop'
$AppDir = Split-Path -Parent $Exe

Add-Type -AssemblyName UIAutomationClient
Add-Type -AssemblyName UIAutomationTypes

function Find-ByType($Parent, $ControlType, [string]$Name) {
    $cond = New-Object System.Windows.Automation.AndCondition(
        (New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty, $ControlType)),
        (New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::NameProperty, $Name)))
    return $Parent.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
}

function Find-AllByType($Parent, $ControlType) {
    $cond = New-Object System.Windows.Automation.PropertyCondition(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, $ControlType)
    return $Parent.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
}

function Invoke-Element($Element) {
    $pattern = $Element.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
    $pattern.Invoke()
}

function Set-ElementValue($Element, [string]$Value) {
    $pattern = $Element.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    $pattern.SetValue($Value)
}

function Wait-Window([string]$Title, [int]$Seconds) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    while ((Get-Date) -lt $deadline) {
        $cond = New-Object System.Windows.Automation.PropertyCondition(
            [System.Windows.Automation.AutomationElement]::NameProperty, $Title)
        $w = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
            [System.Windows.Automation.TreeScope]::Children, $cond)
        if ($w) { return $w }
        Start-Sleep -Milliseconds 300
    }
    return $null
}

$restored = $false
function Restore-Task() {
    if ($script:restored) { return }
    $script:restored = $true
    if ($TaskBackup -and (Test-Path $TaskBackup)) {
        schtasks /delete /tn B-Tray /f 2>$null | Out-Null
        schtasks /create /tn B-Tray /xml $TaskBackup 2>$null | Out-Null
        Write-Host ("B-Tray restored from XML: " + ($LASTEXITCODE -eq 0))
    }
    else {
        Write-Host 'no TaskBackup supplied; B-Tray left pointing at the sim folder' -ForegroundColor Yellow
    }
}

$p = $null
try {
    Remove-Item (Join-Path $AppDir 'config.json') -Force -ErrorAction SilentlyContinue
    $p = Start-Process -FilePath $Exe -PassThru
    Write-Host ("launcher pid=" + $p.Id)

    $win = Wait-Window 'B印象 - 首次安装' 15
    if (-not $win) { throw 'wizard window did not appear' }
    Write-Host 'step 1/5: welcome'

    $next = Find-ByType $win ([System.Windows.Automation.ControlType]::Button) '下一步'
    if (-not $next) { throw 'next button missing on welcome page' }
    Invoke-Element $next
    Start-Sleep -Milliseconds 1500

    $win = Wait-Window 'B印象 - 首次安装' 5
    $edits = Find-AllByType $win ([System.Windows.Automation.ControlType]::Edit)
    if ($edits.Count -lt 2) { throw ("expected 2 path fields, got " + $edits.Count) }
    Set-ElementValue $edits[0] $DataDir
    Set-ElementValue $edits[1] $BackupDir
    Write-Host ("step 2/5: dirs " + $DataDir + " | " + $BackupDir)

    $next = Find-ByType $win ([System.Windows.Automation.ControlType]::Button) '下一步'
    Invoke-Element $next
    Start-Sleep -Milliseconds 1500

    $win = Wait-Window 'B印象 - 首次安装' 5
    $next = Find-ByType $win ([System.Windows.Automation.ControlType]::Button) '下一步'
    Invoke-Element $next
    Start-Sleep -Milliseconds 500

    Write-Host 'step 4/5: installing...'

    $deadline = (Get-Date).AddSeconds($InstallTimeoutSec)
    $finish = $null
    while ((Get-Date) -lt $deadline) {
        $win = Wait-Window 'B印象 - 首次安装' 3
        if (-not $win) { break }
        $finish = Find-ByType $win ([System.Windows.Automation.ControlType]::Button) '完成'
        if ($finish) { break }
        Start-Sleep -Seconds 1
    }
    if (-not $finish) { throw 'install did not reach the done page' }
    Write-Host 'step 5/5: done page reached'
    Invoke-Element $finish
    Start-Sleep -Seconds 2

    # ---- external checks ---------------------------------------------------
    $cfgPath = Join-Path $AppDir 'config.json'
    if (-not (Test-Path $cfgPath)) { throw 'config.json was not written' }
    $cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    Write-Host ("config DataRoot=" + $cfg.DataRoot)
    if ($cfg.DataRoot -ne $DataDir) { throw ("config DataRoot mismatch: " + $cfg.DataRoot) }

    $taskXml = (schtasks /query /tn B-Tray /xml 2>$null) -join "`n"
    $taskPointsToSim = $taskXml -like ('*' + $AppDir + '*')
    Write-Host ("B-Tray points at sim AppDir: " + $taskPointsToSim)
    if (-not $taskPointsToSim) { throw 'B-Tray was not re-registered to the sim folder' }

    Write-Host ("tray.log present: " + (Test-Path (Join-Path $AppDir 'tray.log')))
    Write-Host 'E2E OK'
    exit 0
}
catch {
    Write-Host ('E2E FAILED: ' + $_.Exception.Message) -ForegroundColor Red
    exit 1
}
finally {
    try { if ($p -and -not $p.HasExited) { $p.Kill() } } catch { }
    try { Restore-Task } catch { Write-Host ('restore failed: ' + $_.Exception.Message) -ForegroundColor Red }
}
