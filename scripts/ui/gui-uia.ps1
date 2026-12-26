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
$repo = $Root
Get-ChildItem $repo -File | Where-Object { $_.Extension -in '.cmd', '.exe' } | Copy-Item -Destination $t -Force
foreach ($d in 'scripts', 'share', 'assets', 'lib', 'lang', 'tools') { $sd = Join-Path $repo $d; if (Test-Path $sd) { Copy-Item $sd (Join-Path $t $d) -Recurse -Force } }
$cfg = Get-Content (Join-Path $repo 'config.json') -Raw -Encoding UTF8 | ConvertFrom-Json
$data = Join-Path $t 'data'
$cfg.DataRoot = $data
foreach ($d in $cfg.Dirs.History, $cfg.Dirs.Fav, $cfg.Dirs.Log) { New-Item -ItemType Directory -Path (Join-Path $data $d) -Force | Out-Null }
$cfg | ConvertTo-Json -Depth 10 | Set-Content (Join-Path $t 'config.json') -Encoding UTF8
@{ mode = 'history'; state = 'ok'; attempt = 1; exit = 0; started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); message = 'ok'; log = '' } | ConvertTo-Json | Set-Content (Join-Path $t 'status.json') -Encoding UTF8

# The settings window is the launcher exe's -settings mode. The tray's
# -PopupPreview card is GDI-painted and has no UIA children, so dumping it
# proves nothing about the settings page.
$exe = Get-ChildItem $t -Filter '*.exe' -File |
    Where-Object { $_.Name -notlike '*-*' } |
    Sort-Object Length -Descending | Select-Object -First 1
if (-not $exe) { throw 'launcher exe was not staged' }
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = $exe.FullName
$psi.Arguments = '-settings'
$psi.WorkingDirectory = $t
$psi.UseShellExecute = $false
$p = [System.Diagnostics.Process]::Start($psi)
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
