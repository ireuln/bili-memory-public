# open-bimpression.ps1 -- single reusable entry for B impression.
# If the tray is already running, open the settings page. Otherwise start the tray.
# Kept ASCII-only on purpose: Windows PowerShell 5.1 reads BOM-less .ps1 as GBK.
$ErrorActionPreference = 'SilentlyContinue'
$Root = $PSScriptRoot
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

$tray = $null
try {
    $tray = New-Object System.Threading.Mutex($false, 'Local\BiliMemoryTray')
    $free = $tray.WaitOne(0)
    if ($free) { $tray.ReleaseMutex() }
} catch { $free = $true }

function Start-HiddenScript([string]$Script, [string]$Extra = '') {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ps
    $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $Root $Script) + '"'
    if ($Extra) { $argLine += ' ' + $Extra }
    $psi.Arguments = $argLine
    $psi.WorkingDirectory = $Root
    $psi.UseShellExecute = $false
    [void][System.Diagnostics.Process]::Start($psi)
}

if ($free) {
    Start-HiddenScript 'tray.ps1'
} else {
    # Already running: open the loopback settings page (it opens the browser itself).
    Start-HiddenScript 'settings-server.ps1'
}
