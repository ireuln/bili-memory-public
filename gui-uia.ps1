# Dump the tray settings window's UIA tree so structure can be asserted without eyes.
[CmdletBinding()]
param(
    [string]$Root = $env:TEMP,
    [int]$WaitSeconds = 7,
    [string]$MutexSuffix = '-uia'
)
$ErrorActionPreference = 'Stop'
$stamp = Get-Date -Format 'HHmmss'
$t = Join-Path $env:TEMP ("bili-gui-uia-" + $stamp)
New-Item -ItemType Directory -Path $t -Force | Out-Null
$repo = Split-Path -Parent $PSCommandPath
Get-ChildItem $repo -File | Where-Object { $_.Extension -in '.ps1', '.cmd', '.exe', '.json', '.png', '.ico' } | Copy-Item -Destination $t -Force
foreach ($d in 'share', 'assets', 'lib') { $sd = Join-Path $repo $d; if (Test-Path $sd) { Copy-Item $sd (Join-Path $t $d) -Recurse -Force } }
$cfg = Get-Content (Join-Path $repo 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$data = Join-Path $t 'data'
$cfg.DataRoot = $data
foreach ($d in $cfg.Dirs.History, $cfg.Dirs.Fav, $cfg.Dirs.Log) { New-Item -ItemType Directory -Path (Join-Path $data $d) -Force | Out-Null }
$cfg | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $t 'config.json') -Encoding UTF8
@{ mode = 'history'; state = 'ok'; attempt = 1; exit = 0; started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); message = 'ok'; log = '' } | ConvertTo-Json | Set-Content (Join-Path $t 'status.json') -Encoding UTF8

$tp = Join-Path $t 'tray.ps1'
$txt = Get-Content $tp -Raw -Encoding UTF8
$txt = $txt.Replace("'Local\BiliMemoryTray'", "'Local\BiliMemoryTray$MutexSuffix'")
[System.IO.File]::WriteAllText($tp, $txt, (New-Object System.Text.UTF8Encoding($true)))

$ps = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
$p = Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tp, '-PopupPreview', '-PreviewSeconds', '30') -PassThru
Start-Sleep -Seconds $WaitSeconds
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $p.Id)
$wins = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $cond))
"windows=$($wins.Count)  temp=$t"
$i = 0
foreach ($w in $wins) {
    $i++
    "=== window $i name='$($w.Current.Name)' offscreen=$($w.Current.IsOffscreen) class=$($w.Current.ClassName) ==="
    $kids = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
    "descendants: $($kids.Count)"
    $n = 0
    foreach ($k in $kids) {
        $n++; if ($n -gt 70) { break }
        try { "  {0,-22} {1}" -f $k.Current.ControlType.ProgrammaticName.Replace('ControlType.', ''), $k.Current.Name } catch { }
    }
}
try { $p.Kill() } catch { }
"killed pid=$($p.Id)"
