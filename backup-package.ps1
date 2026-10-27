#requires -version 5.1
<#
  Build an encrypted, portable snapshot of the memory archive.

  Contents: workspace memory files + collector scripts + Bilibili history and
  favorite metadata. Deliberately excluded: browser profile (login state),
  cover images, logs, and the password file itself.

  Outputs:
    1. <ColdBackup>\bili-archive-<stamp>.7z              (second disk, cold copy)
    2. <OneDrive>\<BackupSubdir>\bili-archive-<stamp>.7z (cloud + phone)
    3. a desktop shortcut pointing at the newest archive
    4. a plaintext hint file next to the archive (never contains the password)

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\backup-package.ps1
#>
[CmdletBinding()]
param(
    [int]$Keep = 5,
    [switch]$NoShortcut,
    [switch]$Force,
    [switch]$Verify
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSCommandPath

# All names that are not ASCII come from config.json; PS 5.1 reads this file as
# GBK, so a single CJK literal below would corrupt the whole script.
$Cfg = [System.IO.File]::ReadAllText((Join-Path $Root 'config.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json

function CfgOr {
    param($Obj, [string]$Name, $Fallback)
    if ($Obj -and $Obj.PSObject.Properties[$Name] -and $Obj.PSObject.Properties[$Name].Value) {
        return $Obj.PSObject.Properties[$Name].Value
    }
    return $Fallback
}

$SecretFile = Join-Path $Root 'backup-secret.json'
if (-not (Test-Path $SecretFile)) { throw 'missing backup-secret.json (holds the archive password)' }
$Secret = [System.IO.File]::ReadAllText($SecretFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$Password = [string]$Secret.Password
if (-not $Password) { throw 'backup-secret.json has no Password field.' }

$SevenZip = [string](CfgOr $Cfg 'SevenZip' 'C:\Program Files\7-Zip\7z.exe')
if (-not (Test-Path $SevenZip)) { throw "7z not found at $SevenZip" }

$Workspace = [string](CfgOr $Cfg 'WorkspaceRoot' (Split-Path -Parent (Split-Path -Parent $Root)))
$DataRoot = [string](CfgOr $Cfg 'DataRoot' '')
$ColdBackup = [string](CfgOr $Cfg 'ColdBackup' '')
$OneDrive = [string](CfgOr $Cfg 'OneDrive' 'D:\OneDrive')
$OneSub = [string](CfgOr $Cfg 'BackupSubdir' 'bili-backup')
$HintName = [string](CfgOr $Cfg 'PasswordHintFile' 'password-hint.txt')
$HintText = [string](CfgOr $Cfg 'PasswordHintText' 'The password is my QQ number.')
$ShortcutName = [string](CfgOr $Cfg 'ShortcutName' 'bili-archive-latest.lnk')
$ProgressName = [string](CfgOr $Cfg 'ProgressFileName' 'progress.json')
$WorkspaceFiles = @(CfgOr $Cfg 'WorkspaceFiles' @('AGENTS.md'))

# Backup locations: config.BackupTargets is authoritative; the legacy
# ColdBackup/OneDrive pair is only a fallback for older configs.
$OneDir = Join-Path $OneDrive $OneSub
$Targets = @()
if ($Cfg.BackupTargets) {
    foreach ($t in @($Cfg.BackupTargets)) {
        $tp = if ($t -is [string]) { $t } elseif ($t.Path) { [string]$t.Path } else { '' }
        if ($tp) { $Targets += $tp }
    }
}
if ($Targets.Count -eq 0) { $Targets = @($ColdBackup, $OneDir) }
$Targets = @($Targets | Where-Object { $_ } | Select-Object -Unique)
$Primary = $Targets[0]
$Mirrors = @($Targets | Select-Object -Skip 1)

if ($Verify) {
    Write-Host 'resolved backup targets:'
    $i = 0
    foreach ($t in $Targets) {
        $i++
        $exists = Test-Path $t
        $freeGb = ''
        $writable = 'no'
        if ($exists) {
            try {
                $probe = Join-Path $t ('.probe-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
                [System.IO.File]::WriteAllText($probe, 'x')
                Remove-Item $probe -Force
                $writable = 'yes'
            } catch { $writable = 'no' }
            $drive = (Get-Item $t).PSDrive
            if ($drive) { $freeGb = [string][math]::Round($drive.Free / 1GB, 1) + ' GB free' }
        }
        Write-Host ("  {0}. {1}  exists={2} writable={3} {4}" -f $i, $t, $exists, $writable, $freeGb)
    }
    Write-Host 'nothing was written (verify mode).'
    exit 0
}

foreach ($d in $Targets) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
    Write-Host ('target: ' + $d)
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$stage = Join-Path $env:TEMP ('bili-pkg-' + $stamp)
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $stage | Out-Null

function Copy-Rel {
    param([string]$From, [string]$To)
    if (-not (Test-Path $From)) { Write-Host ('  skip (missing): ' + $From); return }
    New-Item -ItemType Directory -Force -Path $To | Out-Null
    if ((Get-Item $From).PSIsContainer) {
        # copy the CONTENTS, not the folder itself, or the target gains an
        # extra nesting level (memory\memory).
        Copy-Item (Join-Path $From '*') $To -Recurse -Force -ErrorAction SilentlyContinue
    } else {
        Copy-Item $From $To -Force -ErrorAction SilentlyContinue
    }
}

# 1. workspace memory + rules
$wsStage = Join-Path $stage 'workspace'
New-Item -ItemType Directory -Force -Path $wsStage | Out-Null
foreach ($f in $WorkspaceFiles) { Copy-Rel (Join-Path $Workspace $f) $wsStage }
Copy-Rel (Join-Path $Workspace 'memory') (Join-Path $wsStage 'memory')
Copy-Rel (Join-Path $Workspace 'modes') (Join-Path $wsStage 'modes')

# 2. collector scripts and docs (no data, no secrets)
$projStage = Join-Path $stage 'collector'
New-Item -ItemType Directory -Force -Path $projStage | Out-Null
foreach ($pat in @('*.ps1', '*.md', 'config.json', '.session.json')) {
    Get-ChildItem $Root -Filter $pat -File -ErrorAction SilentlyContinue |
        Copy-Item -Destination $projStage -Force -ErrorAction SilentlyContinue
}

# 3. archive text data
if ($DataRoot) {
    $h1 = Join-Path $DataRoot $Cfg.Dirs.History
    $h2 = Join-Path $DataRoot $Cfg.Dirs.Fav
    if (Test-Path $h1) {
        $dst = Join-Path $stage 'bili\history'
        New-Item -ItemType Directory -Force -Path $dst | Out-Null
        Copy-Item (Join-Path $h1 '*.jsonl') $dst -Force -ErrorAction SilentlyContinue
        Copy-Item (Join-Path $h1 'state.json') $dst -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path $h2) {
        $dst = Join-Path $stage 'bili\favorites'
        New-Item -ItemType Directory -Force -Path $dst | Out-Null
        Copy-Item (Join-Path $h2 '*.jsonl') $dst -Force -ErrorAction SilentlyContinue
        Copy-Item (Join-Path $h2 '*.md') $dst -Force -ErrorAction SilentlyContinue
        Copy-Item (Join-Path $h2 $ProgressName) $dst -Force -ErrorAction SilentlyContinue
    }
}

# inventory, so the archive can be checked without extracting it
# .NET instead of Get-FileHash: the cmdlet needs Microsoft.PowerShell.Utility to
# autoload, which breaks when PSModulePath is inherited from a PS7 parent.
function Get-Sha256 {
    param([string]$Path)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        try { $hash = $sha.ComputeHash($fs) } finally { $fs.Dispose() }
    } finally { $sha.Dispose() }
    return ([System.BitConverter]::ToString($hash) -replace '-', '')
}

function Get-Sha256Text {
    param([string]$Text)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Text)) } finally { $sha.Dispose() }
    return ([System.BitConverter]::ToString($hash) -replace '-', '')
}

function New-HardOrCopy {
    # Both targets sit on D:, so one physical copy can back two paths. Falls
    # back to a real copy when the volumes differ or the link fails.
    param([string]$Source, [string]$Dest)
    if (Test-Path $Dest) { Remove-Item $Dest -Force }
    try {
        New-Item -ItemType HardLink -Path $Dest -Target $Source -ErrorAction Stop | Out-Null
        return 'hardlink'
    } catch {
        Copy-Item $Source $Dest -Force
        return 'copy'
    }
}

$inv = Get-ChildItem $stage -Recurse -File | ForEach-Object {
    [pscustomobject]@{
        path   = $_.FullName.Substring($stage.Length + 1)
        bytes  = $_.Length
        sha256 = (Get-Sha256 $_.FullName)
    }
}
$inv | ConvertTo-Json -Depth 3 | Set-Content -Path (Join-Path $stage 'MANIFEST.json') -Encoding UTF8

function Set-DesktopShortcut {
    param([string]$TargetFile, [string]$WorkDir)
    if ($NoShortcut) { return }
    $desk = [Environment]::GetFolderPath('Desktop')
    $lnk = Join-Path $desk $ShortcutName
    $sh = New-Object -ComObject WScript.Shell
    $s = $sh.CreateShortcut($lnk)
    $s.TargetPath = $TargetFile
    $s.WorkingDirectory = $WorkDir
    $s.Description = 'Encrypted Bilibili / memory archive. Password = my QQ number.'
    $s.Save()
    Write-Host ("desktop shortcut: {0}" -f $lnk)
}

# Content fingerprint: identical content means a new archive would only differ
# in timestamps, so skip the work entirely.
$fpSource = ($inv | Sort-Object path | ForEach-Object { $_.path + ':' + $_.bytes + ':' + $_.sha256 }) -join "`n"
$fp = Get-Sha256Text $fpSource
$fpFile = Join-Path $Primary '.last-fingerprint'
$prevFp = ''
if (Test-Path $fpFile) { $prevFp = ([System.IO.File]::ReadAllText($fpFile)).Trim() }

$existing = Get-ChildItem $Primary -Filter 'bili-archive-*.7z' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1

if (-not $Force -and $prevFp -eq $fp -and $existing) {
    Write-Host ("content unchanged since {0}; reusing {1}" -f $existing.LastWriteTime, $existing.Name)
    Set-DesktopShortcut -TargetFile $existing.FullName -WorkDir $Primary
    Remove-Item $stage -Recurse -Force
    Write-Host 'done (skipped rebuild).'
    exit 0
}

$outName = 'bili-archive-' + $stamp + '.7z'
$coldZip = Join-Path $Primary $outName
& $SevenZip a -t7z -mx=5 -mhe=on ("-p" + $Password) $coldZip (Join-Path $stage '*') -r -y | Out-Null
if ($LASTEXITCODE -ne 0) { throw "7z failed with exit code $LASTEXITCODE" }

$sizeKb = [math]::Round((Get-Item $coldZip).Length / 1KB, 1)
Write-Host ("archive: {0} ({1} KB, {2} file(s))" -f $coldZip, $sizeKb, $inv.Count)
[System.IO.File]::WriteAllText($fpFile, $fp, [System.Text.Encoding]::ASCII)

$utf8 = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText((Join-Path $Primary $HintName), $HintText + "`r`n", $utf8)

$shortcutTarget = $coldZip
$shortcutDir = $Primary
foreach ($mirror in $Mirrors) {
    if (-not (Test-Path $mirror)) { New-Item -ItemType Directory -Force -Path $mirror | Out-Null }
    $mirrorZip = Join-Path $mirror $outName
    $linkMode = New-HardOrCopy -Source $coldZip -Dest $mirrorZip
    [System.IO.File]::WriteAllText((Join-Path $mirror $HintName), $HintText + "`r`n", $utf8)
    Write-Host ("mirror: {0} ({1})" -f $mirrorZip, $linkMode)
    $shortcutTarget = $mirrorZip
    $shortcutDir = $mirror
}

Set-DesktopShortcut -TargetFile $shortcutTarget -WorkDir $shortcutDir

# prune old archives in every target
foreach ($dir in $Targets) {
    if (-not (Test-Path $dir)) { continue }
    Get-ChildItem $dir -Filter 'bili-archive-*.7z' | Sort-Object LastWriteTime -Descending |
        Select-Object -Skip $Keep | ForEach-Object {
            Remove-Item $_.FullName -Force
            Write-Host ('pruned: ' + $_.Name)
        }
}

Remove-Item $stage -Recurse -Force
Write-Host 'done.'
# Explicit exit: without it, powershell.exe -File inherits the exit code of the
# last native command (7z), so a warning-free run could still report failure.
exit 0
