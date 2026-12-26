#requires -version 5.1
<#
  Uninstall helper: shows the exact scope first, then removes only what you
  confirm. Nothing is deleted by default except the automation entries.

  Modes:
    .\scripts\uninstall.ps1 -Check     report scope + leftovers, change nothing
    .\scripts\uninstall.ps1 -DryRun    show the plan, change nothing
    .\scripts\uninstall.ps1 -Yes       no prompts; only -RemoveData/-RemoveBackups flags apply
    .\scripts\uninstall.ps1 -NoPause   do not wait for Enter at the end (scripts/tests)

  Exit codes: 0 done, 1 cancelled, 2 config missing and nothing to do, 3 unsafe path.
#>
[CmdletBinding()]
param(
    [switch]$Yes,
    [switch]$DryRun,
    [switch]$Check,
    [switch]$RemoveData,
    [switch]$RemoveBackups,
    [switch]$NoPause
)

$ErrorActionPreference = 'Stop'
# --- encoding bootstrap -------------------------------------------------------
try {
    $script:OutEncoding = New-Object System.Text.UTF8Encoding($false)
    [Console]::OutputEncoding = $script:OutEncoding
    $OutputEncoding = $script:OutEncoding
    try { $Host.UI.RawUI.WindowTitle = 'B印象 - 卸载' } catch { }
    try {
        $bs = $Host.UI.RawUI.BufferSize
        if ($bs.Width -lt 110) { $bs.Width = 110; $Host.UI.RawUI.BufferSize = $bs }
        $ws = $Host.UI.RawUI.WindowSize
        if ($ws.Width -lt 110) { $ws.Width = 110; $Host.UI.RawUI.WindowSize = $ws }
    } catch { }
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
$CfgFile = Join-Path $Root 'config.json'
$Cfg = $null
if (Test-Path $CfgFile) {
    $Cfg = [System.IO.File]::ReadAllText($CfgFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
}

$TaskNames = @('DSH-BiliHistory', 'DSH-BiliFavs', 'DSH-BiliFollows', 'DSH-BiliBackup', 'DSH-BiliCold', 'DSH-BiliSample', 'B-Tray')
# GetFolderPath returns '' when the folder itself is missing (for example when
# the Startup folder was deleted by hand), and the Join-Path below would then
# throw before the uninstaller ever draws a window. Fall back to the documented
# locations so the tool still runs on such machines.
$StartupDir = [Environment]::GetFolderPath('Startup')
if (-not $StartupDir) { $StartupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup' }
$DesktopDir = [Environment]::GetFolderPath('Desktop')
if (-not $DesktopDir) { $DesktopDir = Join-Path $env:USERPROFILE 'Desktop' }

$TrayName = if ($Cfg -and $Cfg.TrayShortcutName) { [string]$Cfg.TrayShortcutName } else { 'bili-tray.lnk' }
$TrayLnk = Join-Path $StartupDir $TrayName
$DesktopName = if ($Cfg -and $Cfg.ShortcutName) { [string]$Cfg.ShortcutName } else { 'bili-archive-latest.lnk' }
$DesktopLnk = Join-Path $DesktopDir $DesktopName
# Program shortcuts created by setup.ps1 (name built from code points).
$AppName = [string][char]0x5370 + [string][char]0x8C61
$AppLnk = Join-Path $DesktopDir ('B' + $AppName + '.lnk')
$ProgramsDir = [Environment]::GetFolderPath('Programs')
if (-not $ProgramsDir) { $ProgramsDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs' }
$AppMenuDir = Join-Path $ProgramsDir $AppName

$DataRoot = if ($Cfg -and $Cfg.DataRoot) { [string]$Cfg.DataRoot } else { '' }
$BackupDirs = @()
if ($Cfg -and $Cfg.BackupTargets) {
    foreach ($t in @($Cfg.BackupTargets)) {
        $p = if ($t -is [string]) { $t } elseif ($t.Path) { [string]$t.Path } else { '' }
        if ($p) { $BackupDirs += $p }
    }
}
if ($Cfg -and $Cfg.ColdBackup) { $BackupDirs += [string]$Cfg.ColdBackup }
$BackupDirs = @($BackupDirs | Where-Object { $_ } | Select-Object -Unique)

# ---------------------------------------------------------------- formatting
function Format-Size {
    param($Bytes)
    if (-not $Bytes -or $Bytes -le 0) { return '0' }
    if ($Bytes -ge 1GB) { return ([math]::Round([double]$Bytes / 1GB, 2).ToString() + ' GB') }
    if ($Bytes -ge 1MB) { return ([math]::Round([double]$Bytes / 1MB, 1).ToString() + ' MB') }
    if ($Bytes -ge 1KB) { return ([math]::Round([double]$Bytes / 1KB, 0).ToString() + ' KB') }
    return ([string]$Bytes + ' B')
}

function Get-SizeText {
    param([string]$Path)
    if (-not $Path -or -not (Test-Path $Path)) { return '0' }
    try {
        $bytes = (Get-ChildItem $Path -Recurse -File -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        return (Format-Size $bytes)
    } catch { return '?' }
}

function Write-Rule {
    param([string]$Color = 'DarkGray')
    Write-Host ('  ' + ('-' * 62)) -ForegroundColor $Color
}

function Write-Head {
    param([string]$Title, [string]$Note = '', [string]$Color = 'Cyan')
    Write-Host ''
    Write-Host ('  ' + $Title) -ForegroundColor $Color
    if ($Note) { Write-Host ('  ' + $Note) -ForegroundColor DarkGray }
    Write-Rule
}

function Write-Item {
    param([string]$Title, [string]$Detail = '', [string[]]$Lines = @(), [string]$Color = 'Gray')
    Write-Host ''
    Write-Host ('    ' + $Title) -ForegroundColor $Color
    if ($Detail) { Write-Host ('    ' + $Detail) -ForegroundColor DarkGray }
    foreach ($l in $Lines) { Write-Host ('    ' + $l) -ForegroundColor DarkGray }
}

function Get-ArchiveFiles {
    foreach ($dir in $BackupDirs) {
        if (-not (Test-Path $dir)) { continue }
        Get-ChildItem $dir -Filter 'bili-archive-*' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^bili-archive-\d{8}-\d{4}\.(7z|zip)$' }
    }
}

$archiveFiles = @(Get-ArchiveFiles)
$archiveBytes = 0
foreach ($f in $archiveFiles) { $archiveBytes += $f.Length }

$tempDirs = @(Get-ChildItem $env:TEMP -Directory -Filter 'bili-pkg-*' -ErrorAction SilentlyContinue) +
            @(Get-ChildItem $env:TEMP -Directory -Filter 'bili-cold-*' -ErrorAction SilentlyContinue)

# A task is ours only when its action points at THIS folder. The delete loop
# already enforced that; the scope listing must use the same test, otherwise a
# sandbox copy promises to delete the real install's task and then quietly skips
# it — the plan would lie about what is going to happen.
function Test-TaskOwned {
    param($Task)
    $act = $Task.Actions | Select-Object -First 1
    if (-not $act) { return $false }
    $wd = [string]$act.WorkingDirectory
    if ($wd) {
        try {
            if ([System.IO.Path]::GetFullPath($wd).TrimEnd('\') -eq [System.IO.Path]::GetFullPath($Root).TrimEnd('\')) { return $true }
        } catch { }
    }
    $argLine = [string]$act.Arguments
    if ($argLine -and $argLine.Contains($Root)) { return $true }
    return $false
}

$taskAll = @(Get-ScheduledTask -TaskName 'DSH-Bili*' -ErrorAction SilentlyContinue) + @(Get-ScheduledTask -TaskName 'B-Tray' -ErrorAction SilentlyContinue)
$taskLeft = @($taskAll | Where-Object { Test-TaskOwned $_ })
$taskForeign = @($taskAll | Where-Object { -not (Test-TaskOwned $_) })
$dataSize = ''
if ($DataRoot) { if (Test-Path $DataRoot) { $dataSize = Get-SizeText $DataRoot } else { $dataSize = '不存在' } }
$toolSize = Get-SizeText $Root

# ------------------------------------------------------------------ scope
Write-Host ''
Write-Host '  B 印 象 · 卸 载' -ForegroundColor White
Write-Host ''
Write-Host '  这个窗口只做三件事：' -ForegroundColor Gray
Write-Host '    1. 停掉每天的自动采集（计划任务和托盘）' -ForegroundColor Gray
Write-Host '    2. 删掉开机启动和桌面上的快捷方式' -ForegroundColor Gray
Write-Host '    3. 按你的选择，删数据目录和备份包（默认都保留）' -ForegroundColor Gray
Write-Host ''
Write-Host '  工具目录本身不会被删，最后会告诉你路径和里面还剩什么。' -ForegroundColor Gray

Write-Head 'A · 会自动删除' '不用你确认，都是入口和临时文件。' 'Green'

Write-Item ('计划任务  ' + $taskLeft.Count + ' 条' + $(if ($taskForeign.Count) { '（另有 ' + $taskForeign.Count + ' 条属于其他安装，不会动）' } else { '' })) `
    '每天 04:00 自动采集用的定时任务。' `
    @('删掉后不会再自动跑；你的数据不受影响。')

Write-Item ('开机启动  ' + $(if (Test-Path $TrayLnk) { '有' } else { '没有' })) `
    $TrayLnk `
    @('登录 Windows 时自动起托盘图标。', '删掉后想用托盘就自己双击 B印象.exe。')

Write-Item ('桌面快捷方式  ' + $(if (Test-Path $DesktopLnk) { '有' } else { '没有' })) `
    $DesktopLnk `
    @('指向最新备份的入口。', '删掉不影响备份文件本身。')

Write-Item ('临时文件  ' + $tempDirs.Count + ' 个') `
    '%TEMP% 里 bili-pkg-* / bili-cold-* 目录' `
    @('打包、冷备份时留下的中间文件，删了不影响任何数据。')

Write-Head 'B · 要你决定' '默认保留。想删就输入 y，直接回车跳过。' 'Yellow'

Write-Item ('[1] 数据目录  ' + $dataSize) `
    $(if ($DataRoot) { $DataRoot } else { '（配置里没有 DataRoot）' }) `
    @('里面是观看记录、收藏、封面、关注，以及浏览器登录态。',
      '删掉不可恢复；登录态也一起没，下次要重新扫码。',
      '想保留历史但换机器，选 n，再把整个目录拷走。') 'White'

if ($archiveFiles.Count -gt 0) {
    Write-Item ('[2] 备份包  ' + $archiveFiles.Count + ' 个文件 / ' + (Format-Size $archiveBytes)) `
        '只删 bili-archive-YYYYMMDD-HHMM.7z/zip 这些文件，所在文件夹保留。' `
        @('如果这些包是你唯一的备份，删掉就真没了。',
          '有冷备份或者网盘副本时，删掉比较省空间。') 'White'
} else {
    Write-Item '[2] 备份包  没有找到' `
        '备份目录里没有 bili-archive-*.7z / *.zip。' `
        @('如果你改过备份路径，这一项就看不到旧包。') 'White'
}

Write-Head 'C · 不会自动删' '这些留给你自己决定，脚本不碰。' 'DarkGray'

Write-Item ('工具目录  ' + $toolSize) `
    $Root `
    @('里面有脚本、config.json、备份密码提示。',
      '所以不由脚本代删——你确认没有要留的东西后，手动删这个文件夹即可。')

# ------------------------------------------------------------------ checks
$doData = [bool]$RemoveData
$doBackups = [bool]$RemoveBackups
$blocked = $false

$activeRuns = @()
try {
    $escRoot = [regex]::Escape($Root)
    $activeRuns = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object {
            $_.CommandLine -and
            $_.CommandLine -match $escRoot -and
            $_.CommandLine -match 'run-task\.ps1|collect\.ps1|backup-package\.ps1|backup-cold\.ps1'
        })
} catch { }
$lockFile = Join-Path $Root 'run.lock'
if ($activeRuns.Count -gt 0 -or (Test-Path $lockFile)) {
    Write-Host ''
    Write-Host '  ! 有采集或备份正在跑，数据目录这次先保留。' -ForegroundColor Yellow
    foreach ($p in $activeRuns) { Write-Host ('    pid ' + $p.ProcessId) -ForegroundColor DarkGray }
    if (Test-Path $lockFile) { Write-Host ('    锁文件 ' + $lockFile) -ForegroundColor DarkGray }
    Write-Host '    等它跑完再执行一次卸载即可。' -ForegroundColor Yellow
    if ($doData) { $doData = $false; $blocked = $true }
}

if ($Check) {
    Write-Head '残留检查' '只读，什么都没改。'
    Write-Host ('    计划任务  ' + $(if ($taskLeft.Count) { ($taskLeft | ForEach-Object { $_.TaskName }) -join ', ' } else { '无' }))
    Write-Host ('    启动链接  ' + $(if (Test-Path $TrayLnk) { '在' } else { '无' }))
    Write-Host ('    桌面链接  ' + $(if (Test-Path $DesktopLnk) { '在' } else { '无' }))
    Write-Host ('    数据目录  ' + $(if ($DataRoot -and (Test-Path $DataRoot)) { '在' } else { '无' }))
    Write-Host ('    备份包    ' + $archiveFiles.Count + ' 个')
    Write-Host ''
    exit 0
}

# ------------------------------------------------------------------ choices
if (-not $Yes -and -not $DryRun) {
    Write-Head '请选择' '输入 y 表示删除，直接回车表示保留。' 'Yellow'
    Write-Host ''
    if ($DataRoot) {
        $a = Read-Host ('    删除 [1] 数据目录（' + $dataSize + '）？[y/N]')
        if ($a -match '^[yY]') { $doData = $true }
    }
    if ($archiveFiles.Count -gt 0) {
        $a = Read-Host ('    删除 [2] ' + $archiveFiles.Count + ' 个备份包（' + (Format-Size $archiveBytes) + '）？[y/N]')
        if ($a -match '^[yY]') { $doBackups = $true }
    }
}

if ($DryRun) {
    Write-Head '试运行' '什么都没改。'
    Write-Host ('    数据目录  ' + $(if ($doData) { '会删除' } else { '保留' }))
    Write-Host ('    备份包    ' + $(if ($doBackups) { '会删除文件' } else { '保留' }))
    Write-Host ('    计划任务  ' + $taskLeft.Count + ' 条、启动/桌面链接、' + $tempDirs.Count + ' 个临时目录 会清理')
    if ($blocked) { Write-Host '    注意：检测到运行中的任务，数据目录没有列入删除。' -ForegroundColor Yellow }
    Write-Host ''
    exit 0
}

if (-not $Yes) {
    $plan = @()
    if ($doData) { $plan += '数据目录' }
    if ($doBackups) { $plan += ($archiveFiles.Count.ToString() + ' 个备份包') }
    if ($plan.Count -eq 0) { $plan = @('只清理入口和临时文件（数据和备份都保留）') }
    Write-Head '最后确认' '这一步不可恢复。' 'Yellow'
    Write-Host ('    将要删除：' + ($plan -join '、')) -ForegroundColor Yellow
    Write-Host ''
    $confirm = Read-Host '    确认执行请输入 DELETE（大写），直接回车取消'
    if ($confirm -ne 'DELETE') {
        Write-Host ''
        Write-Host '  已取消，什么都没改。' -ForegroundColor DarkGray
        Write-Host ''
        exit 1
    }
}

# ------------------------------------------------------------------ actions
Write-Head '开始执行' '按顺序处理，每步都会报告结果。' 'Cyan'

Write-Host ''
Write-Host '  · 停止托盘进程' -ForegroundColor DarkGray
$trayProcs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine -like ('*' + (Get-BiliScriptPath -Name 'tray.ps1' -Root $Root) + '*') })
$stopped = 0
foreach ($p in $trayProcs) {
    try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; $stopped++ } catch { }
}
if ($stopped -gt 0) { Write-Host ('    已停止 ' + $stopped + ' 个') } else { Write-Host '    没在跑' -ForegroundColor DarkGray }

Write-Host ''
Write-Host '  · 删除计划任务' -ForegroundColor DarkGray
$removedTasks = 0
foreach ($name in $TaskNames) {
    $t = Get-ScheduledTask -TaskName $name -ErrorAction SilentlyContinue
    if (-not $t) { continue }
    # Only touch tasks that point at THIS folder: a sandbox/test copy must not
    # delete the real install's task just because the id collides.
    if (-not (Test-TaskOwned $t)) {
        Write-Host ("    跳过 " + $name + "（属于其他安装）") -ForegroundColor DarkGray
        continue
    }
    Unregister-ScheduledTask -TaskName $name -Confirm:$false
    Write-Host ("    已删除 " + $name)
    $removedTasks++
}
if ($removedTasks -eq 0) { Write-Host '    本来就没有' -ForegroundColor DarkGray }

Write-Host ''
Write-Host '  · 删除快捷方式' -ForegroundColor DarkGray
$removedLinks = 0
$ownedRoots = @($Root, $DataRoot) + $BackupDirs
foreach ($lnk in @($TrayLnk, $DesktopLnk, $AppLnk)) {
    if (-not (Test-Path $lnk)) { continue }
    # Skip a shortcut that points somewhere this install does not own, so a copy
    # carrying another install's config cannot wipe its desktop link.
    $target = ''
    try {
        $sh = New-Object -ComObject WScript.Shell
        $target = [string]$sh.CreateShortcut($lnk).TargetPath
    } catch { }
    $owned = $false
    if ($target) {
        foreach ($r in $ownedRoots) {
            if (-not $r) { continue }
            if ($target.StartsWith([System.IO.Path]::GetFullPath($r), [StringComparison]::OrdinalIgnoreCase)) { $owned = $true; break }
        }
    }
    if (-not $owned) {
        Write-Host ("    跳过 " + (Split-Path $lnk -Leaf) + "（指向其他位置）") -ForegroundColor DarkGray
        continue
    }
    Remove-Item $lnk -Force
    Write-Host ("    已删除 " + (Split-Path $lnk -Leaf))
    $removedLinks++
}
if ($removedLinks -eq 0) { Write-Host '    本来就没有' -ForegroundColor DarkGray }
if (Test-Path $AppMenuDir) {
    $ownedMenu = $true
    try {
        $sh = New-Object -ComObject WScript.Shell
        foreach ($m in @(Get-ChildItem $AppMenuDir -Filter '*.lnk' -File -ErrorAction SilentlyContinue)) {
            $target = [string]$sh.CreateShortcut($m.FullName).TargetPath
            if ($target -and -not $target.StartsWith([System.IO.Path]::GetFullPath($Root), [StringComparison]::OrdinalIgnoreCase)) { $ownedMenu = $false }
        }
    } catch { }
    if ($ownedMenu) {
        Remove-Item $AppMenuDir -Recurse -Force
        Write-Host ('    已删除 ' + $AppName + '（开始菜单）')
    } else {
        Write-Host ('    跳过 ' + $AppName + '（开始菜单指向其他位置）') -ForegroundColor DarkGray
    }
}

if ($tempDirs.Count -gt 0) {
    Write-Host ''
    Write-Host '  · 清理临时文件' -ForegroundColor DarkGray
    foreach ($d in $tempDirs) {
        try { Remove-Item $d.FullName -Recurse -Force; Write-Host ('    已删除 ' + $d.Name) } catch { }
    }
}

Write-Host ''
if ($doData -and $DataRoot) {
    $full = [System.IO.Path]::GetFullPath($DataRoot).TrimEnd('\')
    $toolFull = [System.IO.Path]::GetFullPath($Root).TrimEnd('\')
    $rootOfDrive = ($full.Length -eq 3 -and $full.EndsWith(':\'))
    $unsafe = @($env:SystemRoot, $env:USERPROFILE, $env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA, $env:APPDATA)
    if ($rootOfDrive -or ($unsafe -contains $full) -or $full -eq $toolFull -or $toolFull.StartsWith($full + '\')) {
        Write-Host ('  拒绝删除不安全路径：' + $full) -ForegroundColor Red
        Write-Host '  数据目录可能指到了系统目录或工具目录，已停止。' -ForegroundColor Red
        exit 3
    }
    if (Test-Path $full) {
        Write-Host ('  · 删除数据目录（' + $dataSize + '）') -ForegroundColor DarkGray
        Remove-Item -LiteralPath $full -Recurse -Force
        Write-Host ('    已删除 ' + $full)
    }
} elseif ($DataRoot) {
    Write-Host ('  · 数据目录保留：' + $DataRoot) -ForegroundColor DarkGray
}

if ($doBackups) {
    Write-Host ''
    Write-Host '  · 删除备份包' -ForegroundColor DarkGray
    foreach ($f in $archiveFiles) {
        try { Remove-Item -LiteralPath $f.FullName -Force; Write-Host ('    已删除 ' + $f.Name) } catch { }
    }
} elseif ($archiveFiles.Count -gt 0) {
    Write-Host ''
    Write-Host ('  · 备份包保留：' + $archiveFiles.Count + ' 个（' + (Format-Size $archiveBytes) + '）') -ForegroundColor DarkGray
}

# ------------------------------------------------------------------ result
$taskAfter = @(Get-ScheduledTask -TaskName 'DSH-Bili*' -ErrorAction SilentlyContinue)
Write-Head '完成' '下面是删除后的实际状态。' 'Green'
Write-Host ('    计划任务    ' + $(if ($taskAfter.Count) { ($taskAfter | ForEach-Object { $_.TaskName }) -join ', ' } else { '0 条（干净）' }))
Write-Host ('    启动链接    ' + $(if (Test-Path $TrayLnk) { '还在' } else { '已清除' }))
Write-Host ('    桌面链接    ' + $(if (Test-Path $DesktopLnk) { '还在' } else { '已清除' }))
Write-Host ('    数据目录    ' + $(if ($DataRoot -and (Test-Path $DataRoot)) { '还在（' + $dataSize + '）' } else { '已清除' }))
Write-Host ('    备份包      ' + @(Get-ArchiveFiles).Count + ' 个')
Write-Host ''
Write-Host '  还剩一步：手动删掉工具目录' -ForegroundColor Yellow
Write-Host ('    ' + $Root) -ForegroundColor Yellow
Write-Host '  里面还有 config.json 和备份密码提示，所以没让脚本代删。' -ForegroundColor DarkGray
Write-Host ''

if (-not $NoPause) {
    try {
        if ($Host.Name -eq 'ConsoleHost' -and -not [Console]::IsInputRedirected) {
            Write-Host '  按回车关闭窗口…' -ForegroundColor DarkGray
            $null = Read-Host
        }
    } catch { }
}
exit 0
