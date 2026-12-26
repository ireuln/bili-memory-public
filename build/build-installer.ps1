#requires -version 5.1
<#
  Build the user-level installer for B印象.

    pwsh -File .\build\build-installer.ps1
    ... -Version 0.2.0 -NoExt

  Steps:
    1. build-release.ps1 -NoZip  ->  dist\bili-memory-<Version>\
    2. optionally bundle the browser extension (release\bili-impression)
       into <staging>\扩展\bili-impression
    3. compile inno\B印象.iss with ISCC  ->  dist-update\B印象-Setup-<Version>.exe

  The installer is per-user (lowest privileges, %LOCALAPPDATA%\B印象); it
  never touches config.json / data directories, and the launcher wizard
  writes config.json on first run.
#>
[CmdletBinding()]
param(
    [string]$Version = '',
    [switch]$NoExt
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

$Info = [System.IO.File]::ReadAllText((Join-Path $Root 'version.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
if (-not $Version) { $Version = [string]$Info.version }
if (-not $Version) { throw 'version is empty' }

& (Get-BiliScriptPath -Name 'build-release.ps1' -Root $Root) -Version $Version -NoZip
$staging = Join-Path (Join-Path $Root 'dist') ('bili-memory-' + $Version)
if (-not (Test-Path $staging)) { throw ('staging folder missing: ' + $staging) }

if (-not $NoExt) {
    $extSrc = Join-Path $Root '..\..\..\..\git-workspace\projects\2026-11-24-bili-extension\release\bili-impression'
    if ($env:BILI_EXT_SRC) { $extSrc = $env:BILI_EXT_SRC }
    $extDst = Join-Path $staging '扩展\bili-impression'
    if (Test-Path (Join-Path $extSrc 'manifest.json')) {
        if (Test-Path $extDst) { Remove-Item $extDst -Recurse -Force }
        Copy-Item $extSrc $extDst -Recurse -Force
        Write-Host ('extension bundled: ' + $extDst)
    }
    else {
        Write-Host ('extension not found at ' + $extSrc + '; installer skips it') -ForegroundColor Yellow
    }
}

$iscc = @(
    (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
    (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
    (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
if (-not $iscc) {
    $cmd = Get-Command ISCC.exe -ErrorAction SilentlyContinue
    if ($cmd) { $iscc = $cmd.Source }
}
if (-not $iscc) { throw 'ISCC.exe not found: install Inno Setup 6 or add ISCC.exe to PATH' }

$out = Join-Path $Root 'dist-update'
New-Item -ItemType Directory -Force -Path $out | Out-Null
& $iscc ('/DMyAppVersion=' + $Version) ('/DStagingDir=' + $staging) ('/DOutputDir=' + $out) (Join-Path $Root 'build\inno\B印象.iss')
if ($LASTEXITCODE -ne 0) { throw ('ISCC failed with exit ' + $LASTEXITCODE) }

Get-ChildItem $out -Filter '*.exe' | Sort-Object LastWriteTime -Descending | Select-Object -First 1 | ForEach-Object {
    Write-Host ('installer: ' + $_.FullName + ' (' + [math]::Round($_.Length / 1MB, 2) + ' MB)')
}
