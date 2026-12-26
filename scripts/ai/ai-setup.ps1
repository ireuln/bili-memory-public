#requires -version 5.1
<#
  AI auto-config for scene S4 (D306): detect local player executables and write
  <DataRoot>\_ai\players.json. Manual config is only a fallback.
  ASCII-only script.
#>
[CmdletBinding()]
param(
    [string]$DataRootOverride = ''
)

$ErrorActionPreference = 'Stop'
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
$Cfg = $null
$cfgFile = Join-Path $Root 'config.json'
if (Test-Path $cfgFile) {
    try { $Cfg = [System.IO.File]::ReadAllText($cfgFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { }
}
if ($DataRootOverride) { $DataRoot = $DataRootOverride }
elseif ($Cfg -and $Cfg.DataRoot) { $DataRoot = [string]$Cfg.DataRoot }
else { $DataRoot = $Root }

$bases = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA, (Join-Path $env:LOCALAPPDATA 'Programs')) | Where-Object { $_ }

function Find-Exe([string[]]$relPaths) {
    foreach ($b in $bases) {
        foreach ($r in $relPaths) {
            $p = Join-Path $b $r
            if (Test-Path $p) { return $p }
        }
    }
    return $null
}

# dandanplay: prefer the installer's registry record (it may live on any drive).
$ddp = $null
foreach ($rp in @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*', 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*')) {
    $hit = Get-ItemProperty $rp -ErrorAction SilentlyContinue | Where-Object { ($_.DisplayName -match 'dandanplay' -or $_.InstallLocation -match 'dandanplay') -and $_.InstallLocation } | Select-Object -First 1
    if ($hit) {
        $exe = Join-Path ([string]$hit.InstallLocation) 'dandanplay.exe'
        if (Test-Path $exe) { $ddp = $exe; break }
    }
}
if (-not $ddp) { $ddp = Find-Exe @('dandanplay\dandanplay.exe', 'DanDanPlay\DanDanPlay.exe') }

$players = [ordered]@{
    dandanplay = $ddp
    mpv = Find-Exe @('mpv\mpv.exe', 'mpv.net\mpvnet.exe')
    potplayer = Find-Exe @('DAUM\PotPlayer\PotPlayerMini64.exe', 'PotPlayer\PotPlayerMini64.exe')
    systemDefault = $true
}

$aiDir = Join-Path $DataRoot '_ai'
if (-not (Test-Path $aiDir)) { New-Item -ItemType Directory -Path $aiDir -Force | Out-Null }
$outFile = Join-Path $aiDir 'players.json'
[pscustomobject]$players | ConvertTo-Json -Depth 4 | Set-Content -Path $outFile -Encoding UTF8
[pscustomobject]$players | ConvertTo-Json -Compress
