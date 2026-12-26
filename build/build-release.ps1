#requires -version 5.1
<#
  Build a portable distribution folder + zip.

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\build\build-release.ps1
    ... -Version 0.1.1
    ... -NoZip

  Output:
    dist\bili-memory-<version>\        (copy this folder to a USB stick)
    dist\bili-memory-<version>.zip     (same content, one file)

  Never includes: config.json, backup-secret.json, status.json, run.lock,
  .secret-patterns, .git, dist, fetch.ps1, archive-articles.ps1.
  The script list and the docs list are explicit whitelists: a new file does
  not ship until it is added there.
#>
[CmdletBinding()]
param(
    [string]$Version = '',
    [switch]$NoZip,
    [string]$ExtensionSource = ''
)

$ErrorActionPreference = 'Stop'
# --- encoding bootstrap -------------------------------------------------------
# A child PowerShell writes its output as UTF-8 while the parent decodes with
# the ANSI code page, which is how "access denied" turns into mojibake in an
# error dialog. Both sides agreeing on UTF-8 avoids that. A hidden process has
# no console, hence the catch.
try {
    $script:OutEncoding = New-Object System.Text.UTF8Encoding($false)
    [Console]::OutputEncoding = $script:OutEncoding
    $OutputEncoding = $script:OutEncoding
} catch { }
# -----------------------------------------------------------------------------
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
$InfoFile = Join-Path $Root 'version.json'
if (-not (Test-Path $InfoFile)) { throw 'version.json missing' }
$Info = [System.IO.File]::ReadAllText($InfoFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json

if (-not $Version) { $Version = [string]$Info.version }
if (-not $Version) { throw 'version is empty' }

$Name = 'bili-memory-' + $Version
$Dist = Join-Path $Root 'dist'
$OutDir = Join-Path $Dist $Name
if (Test-Path $OutDir) { Remove-Item $OutDir -Recurse -Force }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$files = @(
    'start.cmd',
    'README.md',
    'LICENSE',
    'NOTICE.md',
    'SUPPORT.md',
    'CONTRIBUTING.md',
    'SECURITY.md',
    'CHANGELOG.md',
    'llms.txt',
    'config.example.json',
    'version.json'
)
foreach ($f in $files) {
    $src = Join-Path $Root $f
    if (Test-Path $src) { Copy-Item $src $OutDir -Force }
}

# Whitelist, not "every .ps1 except one": fetch.ps1 (WBI signing) and
# archive-articles.ps1 (article archiving) stay out of every package. Adding a
# script to the product means adding its name here.
$scripts = @(
    'backup-cold.ps1',
    'backup-package.ps1',
    'build-exe.ps1',
    'build-release.ps1',
    'check-update.ps1',
    'collect.ps1',
    'doctor.ps1',
    'drafts.ps1',
    'query.ps1',
    'register-task.ps1',
    'report.ps1',
    'restore.ps1',
    'run-task.ps1',
    'selftest.ps1',
    'settings-server.ps1',
    'setup.ps1',
    'share.ps1',
    'tray.ps1',
    'uninstall.ps1',
    'verify-files.ps1',
    'ai-index.ps1',
    'eval.ps1',
    'preset.ps1',
    'signals.ps1',
    'revisit.ps1',
    'actions.ps1',
    'ai-setup.ps1'
)
foreach ($s in $scripts) {
    $src = Get-BiliScriptPath -Name $s -Root $Root
    if (Test-Path -LiteralPath $src) {
        $rel = $src.Substring($Root.Length).TrimStart('\')
        $dst = Join-Path $OutDir $rel
        $dstDir = Split-Path -Parent $dst
        if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Force -Path $dstDir | Out-Null }
        Copy-Item -LiteralPath $src -Destination $dst -Force
    }
}
foreach ($f in @('settings.html', 'settings.schema.json')) {
    $src = Join-Path $Root ('scripts\ui\' + $f)
    if (Test-Path -LiteralPath $src) {
        $dstDir = Join-Path $OutDir 'scripts\ui'
        if (-not (Test-Path -LiteralPath $dstDir)) { New-Item -ItemType Directory -Force -Path $dstDir | Out-Null }
        Copy-Item -LiteralPath $src -Destination (Join-Path $dstDir $f) -Force
    }
}

foreach ($dir in @('lib', 'tools', 'assets')) {
    $src = Join-Path $Root $dir
    if (Test-Path $src) { Copy-Item $src (Join-Path $OutDir $dir) -Recurse -Force }
}
# tools\shots holds local screenshots of the real archive UI (titles, covers,
# folder names; .gitignore'd on purpose). The rest of tools\ is copied wholesale,
# so drop that folder explicitly before anything is summed or zipped.
$shotsDir = Join-Path $OutDir 'tools\shots'
if (Test-Path -LiteralPath $shotsDir) {
    Remove-Item -LiteralPath $shotsDir -Recurse -Force
    Write-Host 'excluded: tools\shots (local screenshots never ship)'
}

# Docs are also a whitelist (docs/release-include.txt). The demo folder is
# synthetic screenshots referenced by README.md, so it always travels with it.
$docsSrc = Join-Path $Root 'docs'
$docsList = Join-Path $docsSrc 'release-include.txt'
if (Test-Path $docsList) {
    $docsOut = Join-Path $OutDir 'docs'
    New-Item -ItemType Directory -Force -Path $docsOut | Out-Null
    foreach ($line in [System.IO.File]::ReadLines($docsList)) {
        $docName = $line.Trim()
        if (-not $docName -or $docName.StartsWith('#')) { continue }
        $src = Join-Path $docsSrc $docName
        if (Test-Path $src) { Copy-Item $src $docsOut -Force }
    }
    $demo = Join-Path $docsSrc 'demo'
    if (Test-Path $demo) { Copy-Item $demo (Join-Path $docsOut 'demo') -Recurse -Force }
} elseif (Test-Path $docsSrc) {
    Copy-Item $docsSrc (Join-Path $OutDir 'docs') -Recurse -Force
}

# Thin GUI launchers (build\src\Launcher.cs / Uninstaller.cs): build-exe.ps1
# writes them into the repository root, which is their only home. Ship those
# files from there.
$exeBuilder = Get-BiliScriptPath -Name 'build-exe.ps1' -Root $Root
if (Test-Path $exeBuilder) {
    try { & $exeBuilder } catch { Write-Host ('EXE build skipped: ' + $_.Exception.Message) -ForegroundColor Yellow }
}
Get-ChildItem -LiteralPath $Root -Filter '*.exe' -File | Copy-Item -Destination $OutDir -Force

$commit = 'unknown'
$gitExe = ''
foreach ($g in @('git', 'C:\Program Files\Git\cmd\git.exe')) {
    try { $null = & $g --version 2>$null; $gitExe = $g; break } catch { }
}
if ($gitExe) {
    try { $commit = (& $gitExe -C $Root rev-parse --short HEAD 2>$null) } catch { }
}
if (-not $commit) { $commit = 'unknown' }
$build = @(
    'B-Impression portable build',
    '',
    ('version : ' + $Version),
    ('commit  : ' + $commit),
    ('built   : ' + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')),
    ('repo    : ' + $Info.repo),
    ('releases: ' + $Info.releases),
    '',
    'Update:',
    '  1. download the latest release zip from the releases URL above',
    '  2. close the tray icon',
    '  3. replace the scripts in this folder (keep config.json and your DataRoot)',
    '  4. run start.cmd again',
    '',
    'Do not copy config.json / backup-secret.json / login state between machines.'
) -join "`r`n"
[System.IO.File]::WriteAllText((Join-Path $OutDir 'BUILD-INFO.txt'), $build, (New-Object System.Text.UTF8Encoding($false)))

# Bundled browser extension (D306): same source tree, shipped with the package.
$extSrc = $ExtensionSource
if (-not $extSrc) {
    $cand = [System.IO.Path]::GetFullPath((Join-Path $Root '..\..\..\..\git-workspace\projects\2026-11-24-bili-extension\release\bili-impression'))
    if (Test-Path (Join-Path $cand 'manifest.json')) { $extSrc = $cand }
}
if ($extSrc -and (Test-Path (Join-Path $extSrc 'manifest.json'))) {
    $extDst = Join-Path $OutDir '扩展\bili-impression'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $extDst) | Out-Null
    Copy-Item -LiteralPath $extSrc -Destination $extDst -Recurse -Force
    Write-Host ('extension: ' + $extDst)
} else {
    Write-Host 'extension: source not found (pass -ExtensionSource <dir with manifest.json>)' -ForegroundColor Yellow
}

# Integrity manifest: the GUI launcher checks every file against this list on
# startup, so a quarantined/missing script is reported instead of failing silently.
$sums = New-Object System.Collections.ArrayList
Get-ChildItem $OutDir -Recurse -File | Where-Object { $_.Name -ne 'SHA256SUMS.txt' } | ForEach-Object {
    $rel = $_.FullName.Substring($OutDir.Length + 1).Replace('\', '/')
    $hash = (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    [void]$sums.Add($hash + '  ' + $rel)
}
[System.IO.File]::WriteAllLines((Join-Path $OutDir 'SHA256SUMS.txt'), $sums, (New-Object System.Text.UTF8Encoding($false)))

if (-not $NoZip) {
    $zip = Join-Path $Dist ($Name + '.zip')
    if (Test-Path $zip) {
        try { Remove-Item $zip -Force -ErrorAction Stop }
        catch {
            $zip = Join-Path $Dist ($Name + '-' + $commit + '.zip')
            Write-Host ('target zip is locked; writing ' + $zip) -ForegroundColor Yellow
        }
    }
    if (Test-Path $zip) { Remove-Item $zip -Force }
    Compress-Archive -Path (Join-Path $OutDir '*') -DestinationPath $zip -CompressionLevel Optimal -Force
    $size = [math]::Round((Get-Item $zip).Length / 1MB, 2)
    Write-Host ('zip: ' + $zip + ' (' + $size + ' MB)')
}

Write-Host ('folder: ' + $OutDir)
Write-Host 'done.'
