#requires -version 5.1
<#
  Notification-area indicator for the Bilibili archive collector.

  Reads status.json written by run-task.ps1 and shows an original "winged V"
  badge: purple field, gold ring, cream mark, with a pulsing glow. The ring
  colour still encodes state:
    green = last run ok        amber = running
    red   = last run failed    grey  = never ran

  The mark is an original graphic in a Code Geass-ish palette; it is not a
  reproduction of any character art or sigil.

  Animation: a NotifyIcon cannot play video, only swap bitmaps, so frames are
  pre-rendered once per colour and cycled by a timer.

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\tray.ps1
    ... -File .\scripts\tray.ps1 -NoAnimation
#>
[CmdletBinding()]
param(
    [switch]$NoAnimation,
    [int]$FrameCount = 12,
    [int]$FrameDelayMs = 90,
    [switch]$PopupPreview,
    [switch]$MenuPreview,
    [int]$PreviewSeconds = 0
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
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# Single instance: double-clicking the launcher again must not add a second icon.
$trayMutex = New-Object System.Threading.Mutex($false, 'Local\BiliMemoryTray')
if (-not $trayMutex.WaitOne(0)) { exit 0 }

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
$Cfg = [System.IO.File]::ReadAllText((Join-Path $Root 'config.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
. (Join-Path $Root 'lib\ui-lang.ps1')
$Cfg = Merge-UiLanguage -Cfg $Cfg -Root $Root
$AllowLogin = $true
if ($Cfg.PSObject.Properties.Name -contains 'AllowLogin') { $AllowLogin = [bool]$Cfg.AllowLogin }
$DistributionMode = $false
if ($Cfg.PSObject.Properties.Name -contains 'DistributionMode') { $DistributionMode = [bool]$Cfg.DistributionMode }
. (Join-Path $Root 'lib\app-log.ps1')
. (Join-Path $Root 'lib\kernel.ps1')
. (Join-Path $Root 'lib\kernel-health.ps1')
$StatusFile = Join-Path $Root 'status.json'
$DataRoot = [string]$Cfg.DataRoot
$LogDir = Join-Path $DataRoot $Cfg.Dirs.Log
Write-AppLog -Cfg $Cfg -Root $Root -Level info -Message ('tray start pid=' + $PID + ' ui=' + [string]$Cfg.UiLanguage)
Write-AppLog -Cfg $Cfg -Root $Root -Level debug -Message ('root=' + $Root + ' data=' + $DataRoot)

# A single throwing event handler must not take the tray down. By default
# WinForms shows the "unhandled exception" dialog and the process exits, so one
# bad click (or a queued event after a form was disposed) kills the icon until
# the next logon. Catch it, log it, keep running.
try {
    [System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
} catch { }
[System.Windows.Forms.Application]::add_ThreadException({
    param($sender, $e)
    try {
        Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message ('ui exception caught: ' + $e.Exception.GetType().Name + ': ' + $e.Exception.Message)
    } catch { }
})

$L = $Cfg.Tray
function Lbl { param([string]$Key, [string]$Fallback) if ($L -and $L.PSObject.Properties[$Key]) { return [string]$L.PSObject.Properties[$Key].Value } return $Fallback }

$TxtOk = Lbl 'okPrefix' 'Bili archive'
$TxtRunning = Lbl 'running' 'running'
$TxtFail = Lbl 'failed' 'failed'
$TxtUnknown = Lbl 'unknown' 'not run yet'
$MenuHistory = Lbl 'menuHistory' 'Collect history now'
$MenuFav = Lbl 'menuFav' 'Collect favorites now'
$MenuFollow = Lbl 'menuFollow' 'Refresh follows now'
$MenuReport = Lbl 'menuReport' 'Build a report'
$MenuShare = Lbl 'menuShare' 'Build a share card'
$MenuBackup = Lbl 'menuBackup' 'Backup now'
$MenuCold = Lbl 'menuCold' 'Cold text backup now'
$MenuOpen = Lbl 'menuOpen' 'Open archive folder'
$MenuLog = Lbl 'menuLog' 'Open latest log'
$MenuHelp = Lbl 'menuHelp' 'Open help'
$MenuSettings = Lbl 'menuSettings' 'Features & settings'
$MenuUpdate = Lbl 'menuUpdate' 'Check for updates'
$MenuExit = Lbl 'menuExit' 'Exit'
$MenuLogin = Lbl 'menuLogin' '扫码登录'
$MenuExt = Lbl 'menuExt' '安装浏览器扩展'
$MenuExtOk = Lbl 'menuExtOk' '扩展已安装'
$MenuData = Lbl 'menuData' '数据速览'
$MenuWatch = Lbl 'menuWatch' '评论监控'
$MenuSettingsGroup = Lbl 'menuSettingsGroup' '设置'
$PopupTitle = Lbl 'popupTitle' '数据速览'
$PopupEmpty = Lbl 'popupEmpty' '还没有数据，先采集一次'
$PopupHint = Lbl 'popupHint' '点击别处关闭'
$NoLog = Lbl 'noLog' '还没有日志'

# ---------------------------------------------------------------- drawing

function Get-GlyphPath {
    # Turn a character into a vector path scaled into a target rectangle.
    # The matrix is built explicitly (M11,M12,M21,M22,OffsetX,OffsetY) instead of
    # chaining Scale/Translate, because GDI+ prepends those and the result is
    # easy to get wrong.
    param([string]$Text, [string]$Family, [int]$Style, [System.Drawing.RectangleF]$Target)
    $fam = New-Object System.Drawing.FontFamily $Family
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $p.AddString($Text, $fam, $Style, 100, (New-Object System.Drawing.PointF 0, 0), [System.Drawing.StringFormat]::GenericTypographic)
    $b = $p.GetBounds()
    if ($b.Width -le 0 -or $b.Height -le 0) { return $p }
    $sx = $Target.Width / $b.Width
    $sy = $Target.Height / $b.Height
    $ox = $Target.X - $b.X * $sx
    $oy = $Target.Y - $b.Y * $sy
    $m = New-Object System.Drawing.Drawing2D.Matrix -ArgumentList $sx, 0, 0, $sy, $ox, $oy
    $p.Transform($m)
    $m.Dispose(); $fam.Dispose()
    return $p
}
function New-TrayBitmap {
    param([string]$Color, [double]$Phase, [switch]$Animated, [int]$Size = 128)
    $base = switch ($Color) {
        'green' { [System.Drawing.Color]::FromArgb(58, 176, 92) }
        'amber' { [System.Drawing.Color]::FromArgb(240, 176, 32) }
        'red'   { [System.Drawing.Color]::FromArgb(224, 62, 74) }
        default { [System.Drawing.Color]::FromArgb(150, 146, 164) }
    }
    $size = $Size
    $bmp = New-Object System.Drawing.Bitmap $size, $size
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)
    $s = $size / 32.0

    # radial-gradient field
    $fp = New-Object System.Drawing.Drawing2D.GraphicsPath
    $fp.AddEllipse((1.4 * $s), (1.4 * $s), (29.2 * $s), (29.2 * $s))
    $pg = New-Object System.Drawing.Drawing2D.PathGradientBrush $fp
    $pg.CenterPoint = (New-Object System.Drawing.PointF (12.5 * $s), (11 * $s))
    $pg.CenterColor = [System.Drawing.Color]::FromArgb(118, 84, 170)
    $pg.SurroundColors = @([System.Drawing.Color]::FromArgb(42, 26, 68))
    $g.FillPath($pg, $fp)

    if ($Animated) {
        for ($k = 3; $k -ge 1; $k--) {
            $a = [int]((16 + 78 * $Phase) * $k / 6)
            if ($a -lt 1) { continue }
            $gb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb($a, 255, 222, 110))
            $rr = (5 + 2.4 * $k) * $s
            $g.FillEllipse($gb, (16 * $s - $rr), (16 * $s - $rr), (2 * $rr), (2 * $rr))
            $gb.Dispose()
        }
    }

    $ring = New-Object System.Drawing.Pen $base, (2.6 * $s)
    $g.DrawEllipse($ring, (2.0 * $s), (2.0 * $s), (28.0 * $s), (28.0 * $s))

    # the V comes from Segoe UI Bold, so the letterform is a real typeface
    $target = New-Object System.Drawing.RectangleF -ArgumentList (10.2 * $s), (10.2 * $s), (11.6 * $s), (13.8 * $s)
    $vp = Get-GlyphPath -Text 'V' -Family 'Segoe UI' -Style ([int][System.Drawing.FontStyle]::Bold) -Target $target
    $shm = New-Object System.Drawing.Drawing2D.Matrix
    $shm.Translate(0.5 * $s, 0.7 * $s)
    $shp = $vp.Clone()
    $shp.Transform($shm)
    $sb = New-Object System.Drawing.SolidBrush ([System.Drawing.Color]::FromArgb(110, 0, 0, 0))
    $g.FillPath($sb, $shp)
    $ink = New-Object System.Drawing.Drawing2D.LinearGradientBrush (
        (New-Object System.Drawing.PointF (0), (8 * $s)),
        (New-Object System.Drawing.PointF (0), (26 * $s)),
        [System.Drawing.Color]::White,
        [System.Drawing.Color]::FromArgb(255, 226, 212, 182))
    $g.FillPath($ink, $vp)

    $g.Dispose()
    $fp.Dispose(); $pg.Dispose(); $ring.Dispose()
    $vp.Dispose(); $shp.Dispose(); $shm.Dispose(); $sb.Dispose(); $ink.Dispose()

    return $bmp
}

# ---------------------------------------------------------------- tray

$script:frameCache = @{}
$script:frames = @()
$script:frameIdx = 0
$script:currentColor = ''
$script:popup = $null; $script:popupUpdate = $null
$script:popupPinned = $false
$script:popupTimer = $null
$script:popupWasRunning = $null
$script:popupCloseAt = $null
$script:lastRunning = $false
$script:kernelHealth = $null
$script:lastKernelAlertKey = $null
$script:bridgeProc = $null
$script:PreviewMode = [bool]($PopupPreview -or $MenuPreview -or ($PreviewSeconds -gt 0))
$script:autoUnpinAt = $null
$script:runAlive = $true
$script:popupCloseRect = $null
$script:jobs = @()
$script:popupJobCount = 0
$script:jobScanTick = 0
# Floating-card state owned by lib\card.ps1 (kept here so every handler sees them).
$script:cardMode = ''
$script:cardRegion = $null
$script:popupRoot = $null
$script:rotTimer = $null
$script:popupSnap = $null
$script:nextRunText = ''
$script:popupShown = Get-Date

# Menu groups, top to bottom:
#   1 collect / 2 produce / 3 back up / 4 look at it / 5 settings / exit
# Settings sits alone behind a separator and its own submenu so that a routine
# action ("collect now") can never be mis-clicked for a configuration change.
$context = New-Object System.Windows.Forms.ContextMenuStrip
$miLogin = $context.Items.Add($MenuLogin)
if (-not $AllowLogin) { $miLogin.Enabled = $false }
$miExt = New-Object System.Windows.Forms.ToolStripMenuItem $MenuExt
[void]$context.Items.Insert(1, $miExt)
$miExt.ToolTipText = '首次安装后需要手动加载一次扩展：开发者模式 → 加载已解压的扩展程序'
[void]$context.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miHistory = $context.Items.Add($MenuHistory)
$miFav = $context.Items.Add($MenuFav)
$miFollow = $context.Items.Add($MenuFollow)
[void]$context.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miReport = $context.Items.Add($MenuReport)
$miShare = $context.Items.Add($MenuShare)
[void]$context.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miBackup = $context.Items.Add($MenuBackup)
$miCold = $context.Items.Add($MenuCold)
[void]$context.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miData = $context.Items.Add($MenuData)
$miWatch = $context.Items.Add($MenuWatch)
if ($DistributionMode) { $miWatch.Visible = $false }
$miOpen = $context.Items.Add($MenuOpen)
$miLog = $context.Items.Add($MenuLog)
$miHelp = $context.Items.Add($MenuHelp)
[void]$context.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miSettingsGroup = New-Object System.Windows.Forms.ToolStripMenuItem $MenuSettingsGroup
$miSettingsGroup.Font = New-Object System.Drawing.Font($miSettingsGroup.Font, [System.Drawing.FontStyle]::Bold)
[void]$context.Items.Add($miSettingsGroup)
$miSettings = $miSettingsGroup.DropDownItems.Add($MenuSettings)
$miUpdate = $miSettingsGroup.DropDownItems.Add($MenuUpdate)
[void]$context.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miExit = $context.Items.Add($MenuExit)

$tray = New-Object System.Windows.Forms.NotifyIcon
$tray.ContextMenuStrip = $context
$tray.Visible = $true
$tray.Text = $TxtOk + ': ' + $TxtUnknown

function ConvertTo-IcoFile {
    # Assemble a real multi-size .ico (PNG payloads, Vista+). Windows then picks
    # the exact size it needs instead of scaling a 32px bitmap down to 16px.
    param([System.Drawing.Bitmap[]]$Images, [string]$Path)
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter $ms
    $bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$Images.Count)
    $offset = 6 + 16 * $Images.Count
    $payloads = New-Object System.Collections.ArrayList
    foreach ($img in $Images) {
        $pms = New-Object System.IO.MemoryStream
        $img.Save($pms, [System.Drawing.Imaging.ImageFormat]::Png)
        $bytes = $pms.ToArray()
        $pms.Dispose()
        [void]$payloads.Add($bytes)
        $w = if ($img.Width -ge 256) { 0 } else { $img.Width }
        $h = if ($img.Height -ge 256) { 0 } else { $img.Height }
        $bw.Write([byte]$w); $bw.Write([byte]$h)
        $bw.Write([byte]0); $bw.Write([byte]0)
        $bw.Write([uint16]1); $bw.Write([uint16]32)
        $bw.Write([uint32]$bytes.Length)
        $bw.Write([uint32]$offset)
        $offset += $bytes.Length
    }
    foreach ($b in $payloads) { $bw.Write($b) }
    $bw.Flush()
    [System.IO.File]::WriteAllBytes($Path, $ms.ToArray())
    $bw.Dispose(); $ms.Dispose()
}

function New-TrayIcon {
    # Render once at 4x, then downsample to each size: supersampling keeps the
    # small sizes clean without needing a bigger drawing.
    param([string]$Color, [double]$Phase, [switch]$Animated)
    $sizes = @(16, 20, 24, 32, 48)
    $big = New-TrayBitmap -Color $Color -Phase $Phase -Animated:$Animated
    $list = New-Object System.Collections.ArrayList
    foreach ($sz in $sizes) {
        $b = New-Object System.Drawing.Bitmap $sz, $sz
        $g = [System.Drawing.Graphics]::FromImage($b)
        $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
        $g.DrawImage($big, 0, 0, $sz, $sz)
        $g.Dispose()
        [void]$list.Add($b)
    }
    $tmp = Join-Path $env:TEMP ('bili-ico-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.ico')
    ConvertTo-IcoFile -Images $list.ToArray() -Path $tmp
    $ico = New-Object System.Drawing.Icon $tmp
    $big.Dispose()
    foreach ($b in $list) { $b.Dispose() }
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    return $ico
}
function Get-Frames {
    param([string]$Color)
    # Only the "running" state animates; everything else is a single frame.
    $animate = ($Color -eq 'amber') -and (-not $NoAnimation)
    $key = if ($animate) { $Color + '|anim' } else { $Color + '|static' }
    if ($script:frameCache.ContainsKey($key)) { return $script:frameCache[$key] }
    $arr = @()
    if ($animate) {
        for ($i = 0; $i -lt $FrameCount; $i++) {
            $phase = 0.5 - 0.5 * [math]::Cos(2 * [math]::PI * $i / $FrameCount)
            $arr += (New-TrayIcon -Color $Color -Phase $phase -Animated)
        }
    } else {
        $arr += (New-TrayIcon -Color $Color -Phase 0)
    }
    $script:frameCache[$key] = $arr
    return $arr
}
function Set-TrayColor {
    param([string]$Color, [string]$Tooltip)
    if ($Color -ne $script:currentColor) {
        $script:currentColor = $Color
        $script:frames = Get-Frames $Color
        $script:frameIdx = 0
        if ($script:frames.Count -gt 0) { $tray.Icon = $script:frames[0] }
    }
    if ($Tooltip) {
        if ($Tooltip.Length -gt 63) { $Tooltip = $Tooltip.Substring(0, 63) }
        $tray.Text = $Tooltip
    }
}

Set-TrayColor 'grey' ($TxtOk + ': ' + $TxtUnknown)

function Get-Status {
    if (-not (Test-Path $StatusFile)) { return $null }
    try { return ([System.IO.File]::ReadAllText($StatusFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json) } catch { return $null }
}

function Get-KernelHealthSnapshot {
    try {
        $summary = Get-BiliKernelSummary -Root $Root
        return (Get-BiliKernelHealthView -Summary $summary)
    } catch {
        return (Get-BiliKernelHealthView -ReadError $_.Exception.Message)
    }
}

function Get-KernelAlertBody {
    param($Health)
    $lines = @()
    if ($Health.ReadError) {
        $err = [string]$Health.ReadError
        if ($err.Length -gt 90) { $err = $err.Substring(0, 90) + '…' }
        $lines += ('无法读取后台调度状态：' + $err)
    }
    if ($Health.DegradedReason) {
        $lines += '状态曾损坏并已重建；请运行 tools\kernel-status.ps1 查看隔离证据。'
    }
    if ($Health.Recovered) {
        $lines += '已从备份恢复状态，下一轮调度会写回健康主文件。'
    }
    $labels = @{
        failed   = '启动/运行失败'
        blocked  = '繁忙重试已达上限'
        pending  = '正在等待重试'
        starting = '启动中'
        running  = '运行中'
        idle     = '已取消'
    }
    foreach ($item in @($Health.Attention)) {
        $state = [string]$item.State
        $label = if ($labels.ContainsKey($state)) { $labels[$state] } else { $state }
        $line = [string]$item.Mode + '：' + $label
        if ($item.LastError) {
            $err = [string]$item.LastError
            if ($err.Length -gt 64) { $err = $err.Substring(0, 64) + '…' }
            $line += '（' + $err + '）'
        }
        $lines += $line
    }
    if ($lines.Count -eq 0) { $lines += '后台调度需要检查，请打开诊断。' }
    $body = ($lines -join '；')
    if ($body.Length -gt 220) { $body = $body.Substring(0, 220) + '…' }
    return $body
}

function Get-KernelTooltip {
    param($Health)
    if (-not $Health -or $Health.Level -ne 'attention') { return '' }
    if ($Health.Severity -eq 'error') { return ('B印象 · 后台需处理 ' + [string]$Health.AlertCount + ' 项') }
    return ('B印象 · 后台提醒 ' + [string]$Health.AlertCount + ' 项')
}

function Get-ArchiveBridgeOptions {
    $raw = $null
    if ($Cfg.PSObject.Properties['ArchiveBridge']) { $raw = $Cfg.ArchiveBridge }
    $enabled = $false
    $inbox = Join-Path $env:USERPROFILE 'Downloads'
    $done = Join-Path $DataRoot '导出\已导入'
    $interval = 30
    if ($raw) {
        if ($raw.PSObject.Properties['Enabled']) { $enabled = [bool]$raw.Enabled }
        if ($raw.PSObject.Properties['InboxDir'] -and -not [string]::IsNullOrWhiteSpace([string]$raw.InboxDir)) {
            $inbox = [string]$raw.InboxDir
        }
        if ($raw.PSObject.Properties['DoneDir'] -and -not [string]::IsNullOrWhiteSpace([string]$raw.DoneDir)) {
            $done = [string]$raw.DoneDir
        }
        if ($raw.PSObject.Properties['IntervalSeconds']) {
            $n = 0
            if ([int]::TryParse([string]$raw.IntervalSeconds, [ref]$n)) { $interval = [Math]::Min(3600, [Math]::Max(5, $n)) }
        }
    }
    return [pscustomobject]@{
        Enabled = $enabled
        InboxDir = $inbox
        DoneDir = $done
        StateDir = (Join-Path $Root 'bridge-runtime')
        IntervalSeconds = $interval
    }
}

function Ensure-ArchiveBridge {
    if ($script:PreviewMode) { return }
    $opt = Get-ArchiveBridgeOptions
    if (-not $opt.Enabled) { return }
    if ($script:bridgeProc -and -not $script:bridgeProc.HasExited) { return }
    if ($script:bridgeProc) {
        try { $script:bridgeProc.Dispose() } catch { }
        $script:bridgeProc = $null
    }
    $bridgeScript = Join-Path $Root 'tools\archive-bridge.ps1'
    if (-not (Test-Path -LiteralPath $bridgeScript)) {
        Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message 'archive bridge enabled but tools\archive-bridge.ps1 is missing'
        return
    }
    if (-not (Test-Path -LiteralPath $opt.StateDir)) { [void](New-Item -ItemType Directory -Path $opt.StateDir -Force) }
    $outLog = Join-Path $opt.StateDir 'bridge-out.log'
    $errLog = Join-Path $opt.StateDir 'bridge-error.log'
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $bridgeScript + '"' +
        ' -InboxDir "' + $opt.InboxDir + '" -DoneDir "' + $opt.DoneDir + '" -Archive "' + $DataRoot + '" -StateDir "' + $opt.StateDir + '"' +
        ' -Watch -IntervalSeconds ' + [string]$opt.IntervalSeconds + ' -ParentPid ' + [string]$PID + ' -Json'
    try {
        $script:bridgeProc = Start-Process -FilePath $ps -ArgumentList $argLine -WindowStyle Hidden -PassThru -RedirectStandardOutput $outLog -RedirectStandardError $errLog
        Write-AppLog -Cfg $Cfg -Root $Root -Level info -Message ('archive bridge started pid=' + [string]$script:bridgeProc.Id + ' interval=' + [string]$opt.IntervalSeconds)
    } catch {
        $script:bridgeProc = $null
        Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message ('archive bridge start failed: ' + $_.Exception.Message)
    }
}

function Stop-ArchiveBridge {
    if (-not $script:bridgeProc) { return }
    try {
        if (-not $script:bridgeProc.HasExited) {
            $script:bridgeProc.Kill()
            [void]$script:bridgeProc.WaitForExit(2000)
        }
    } catch { }
    try { $script:bridgeProc.Dispose() } catch { }
    $script:bridgeProc = $null
}

function Update-Tray {
    $s = Get-Status
    $script:kernelHealth = Get-KernelHealthSnapshot
    $state = if ($s) { [string]$s.state } else { '' }
    $failStamp = if ($s) { [string]$s.started } else { '' }
    # A worker failure normally reaches the legacy status notice too. Let that
    # more specific message speak once, while this kernel alert owns degraded
    # or blocked conditions that never appear in status.json.
    $legacyWillNotify = [bool]($s -and $state -ne 'ok' -and $state -ne 'running' -and $failStamp -and
        $script:lastFailStamp -ne $failStamp -and (Get-Command Show-Notice -ErrorAction SilentlyContinue))
    if ($script:kernelHealth.Level -eq 'attention') {
        $alertKey = [string]$script:kernelHealth.Fingerprint
        if ($script:lastKernelAlertKey -ne $alertKey) {
            # Ordinary busy retries only colour the tooltip; notify for real
            # failures, recovery from backup, degraded rebuilds or read errors.
            $shouldNotify = [bool]($script:kernelHealth.Severity -eq 'error' -or $script:kernelHealth.Recovered -or
                $script:kernelHealth.DegradedReason -or $script:kernelHealth.ReadError)
            if ($shouldNotify -and -not $legacyWillNotify) {
                $title = 'B印象 · 后台调度需处理'
                $body = Get-KernelAlertBody -Health $script:kernelHealth
                $shown = $false
                if (Get-Command Show-ToastNotice -ErrorAction SilentlyContinue) {
                    $shown = [bool](Show-ToastNotice -Title $title -Body $body)
                }
                if (-not $shown -and $tray) {
                    $tray.ShowBalloonTip(8000, $title, $body, [System.Windows.Forms.ToolTipIcon]::Warning)
                }
            }
            $script:lastKernelAlertKey = $alertKey
        }
    } else {
        $script:lastKernelAlertKey = $null
    }
    # A scheduled job can start while nobody is looking: pop the card the first
    # time we see "running", so the job is visible without hunting for the tray.
    $script:jobs = @(Get-RunningJobs)
    $nowRunning = ($script:jobs.Count -gt 0 -or ($s -and [string]$s.state -eq 'running'))
    if ($nowRunning) {
        # status.json can say "running" forever if the wrapper dies; check that
        # a run-task process actually exists before believing it.
        $alive = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
                   Where-Object { $_.CommandLine -and $_.CommandLine -like '*run-task.ps1*' })
        $script:runAlive = ($alive.Count -gt 0)
    } else {
        $script:runAlive = $true
    }
    if ($nowRunning -and -not $script:lastRunning) {
        # Update-Tray also runs once at the top of this script, before the popup
        # functions are defined, so check the command exists before calling it.
        if (Get-Command Show-DataPopup -ErrorAction SilentlyContinue) {
            if (-not ($script:popup -and -not $script:popup.IsDisposed)) { Show-DataPopup -Auto }
        }
    }
    # A manual/hover card stops its job timer once idle. If another job starts
    # before the next transition is observed, re-arm from the running state
    # itself rather than from the transition flag (otherwise the card goes stale).
    if ($nowRunning -and $script:popup -and -not $script:popup.IsDisposed -and (Get-Command Start-PopupTimer -ErrorAction SilentlyContinue)) {
        Start-PopupTimer
    }
    $script:lastRunning = $nowRunning
    if (-not $s) {
        if ($script:kernelHealth.Level -eq 'attention') {
            Set-TrayColor $script:kernelHealth.Color (Get-KernelTooltip -Health $script:kernelHealth)
        } else {
            Set-TrayColor 'grey' ($TxtOk + ': ' + $TxtUnknown)
        }
        return
    }
    # Speak up once when a run ends badly: otherwise the only clue is a red
    # icon, and a failed collect looks exactly like "nothing happened".
    # Dedupe by the run's start stamp, not by state: two failures in a row are
    # fail -> fail, and a transition check would swallow the second one.
    if ($state -ne 'ok' -and $state -ne 'running' -and $failStamp -and $script:lastFailStamp -ne $failStamp) {
        # Set the stamp BEFORE the modal notice: MessageBox runs a nested message
        # loop, so the timer re-enters Update-Tray while the box is open. Without
        # this the same failure stacks dialog after dialog ("一直在弹").
        $script:lastFailStamp = $failStamp
        if (Get-Command Show-Notice -ErrorAction SilentlyContinue) {
            # The stored message is a log tail ("ts [INFO] ... | ts [ERROR] ...").
            # Show the last ERROR line only and translate the codes we know: a
            # wall of log text reads like a crash, not like a reason.
            $raw = [string]$s.message
            $brief = ''
            foreach ($ln in ($raw -split '\|')) { if ($ln -match '\[ERROR\]') { $brief = $ln.Trim() } }
            if (-not $brief -and $raw -match '\[ERROR\]') { $brief = $raw }
            if ([string]$s.exit -eq '124') { $brief = '超时：这次采集没在限定时间内完成（exit 124）。' }
            elseif ($brief -match 'not_logged_in|code=-101') { $brief = '没有登录：先用浏览器登录 B 站，再点一次采集。' }
            elseif ($brief -match 'timeout') { $brief = '超时：这次采集没有在限定时间内完成。' }
            elseif (-not $brief -or $brief -match '\[INFO\]') {
                # No ERROR line in the stored tail: say so instead of dumping
                # INFO lines, which read like a crash report with no cause.
                $brief = '这次采集没有成功，但日志里没有 ERROR 行（多半是进程被中断或超时）。详情见日志。'
            }
            elseif ($brief.Length -gt 120) { $brief = $brief.Substring(0, 120) + '…' }
            if (-not $brief) { $brief = '这次采集没有成功，详情见日志。' }
            # Prefer a system toast: it lands in the notification centre and does
            # not steal focus. Only fall back to the modal box when WinRT is
            # unavailable (old Windows, locked-down policy).
            if (-not (Show-ToastNotice -Title ($TxtOk + ' · ' + $TxtFail) -Body $brief)) {
                Show-Notice '采集失败' $brief 'info'
            }
            $script:lastFailStamp = $failStamp
        }
    }
    $script:lastState = $state
    if ($state -eq 'running') {
        Set-TrayColor 'amber' ($TxtOk + ': ' + $TxtRunning)
    } elseif ($state -eq 'ok') {
        Set-TrayColor 'green' ($TxtOk + ': OK ' + [string]$s.ended)
    } else {
        Set-TrayColor 'red' ($TxtOk + ': ' + $TxtFail + ' ' + [string]$s.ended)
    }
    if ($script:kernelHealth.Level -eq 'attention') {
        Set-TrayColor $script:kernelHealth.Color (Get-KernelTooltip -Health $script:kernelHealth)
    }
}

function Start-ShareCard {
    # -Open makes share.ps1 hand the finished PNG to the default image viewer.
    # No -NoExit here: the card is the result, the console is just noise.
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $ps -WindowStyle Minimized -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Get-BiliScriptPath -Name 'share.ps1' -Root $Root), '-Open'
    ) | Out-Null
}
function Start-ScriptVisible {
    param([string]$Script, [string]$Extra = '')
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $line = '-NoProfile -ExecutionPolicy Bypass -NoExit -File "' + (Get-BiliScriptPath -Name $Script -Root $Root) + '"'
    if ($Extra) { $line = $line + ' ' + $Extra }
    Start-Process -FilePath $ps -ArgumentList $line | Out-Null
}

# ---------------------------------------------------------------- data popup
# Floating card lives in lib\card.ps1: WPF only, explicit hover/auto/manual modes,
# no-activate read-only cards, and a single owner for timers and close handlers.
. (Join-Path $Root 'lib\card.ps1')

function Get-SoundMode {
    # Mirrors build\src\UiNotice.cs: soft = our own low chime, system = stock
    # MessageBox with its built-in chime, off = silent.
    # Re-read the file every time: the tray lives for days and the setting must
    # take effect without restarting it.
    try {
        $cfgFile = Join-Path $Root 'config.json'
        if (Test-Path -LiteralPath $cfgFile) {
            $text = [System.IO.File]::ReadAllText($cfgFile, [System.Text.Encoding]::UTF8)
            $m = [regex]::Match($text, '"Sound"\s*:\s*"(soft|system|off)"')
            if ($m.Success) { return $m.Groups[1].Value.ToLowerInvariant() }
        }
    } catch { }
    return 'soft'
}

function Play-SoftChime {
    try {
        $wav = Join-Path $Root 'assets\chime-soft.wav'
        if (Test-Path -LiteralPath $wav) {
            $player = New-Object System.Media.SoundPlayer $wav
            $player.Play()
        }
    } catch { }
}

function Show-ToastNotice {
    # Non-modal system toast (WinRT). Returns $false when this machine cannot
    # show one, so callers can fall back to a message box or balloon.
    param([string]$Title, [string]$Body)
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $aumid = 'Bimpression'
        $reg = 'HKCU:\Software\Classes\AppUserModelId\' + $aumid
        if (-not (Test-Path $reg)) {
            New-Item -Path $reg -Force | Out-Null
            New-ItemProperty -Path $reg -Name 'DisplayName' -Value 'Bimpression' -PropertyType String -Force | Out-Null
        }
        $safeTitle = [System.Security.SecurityElement]::Escape([string]$Title)
        $safeBody = [System.Security.SecurityElement]::Escape([string]$Body)
        $xml = '<toast><visual><binding template="ToastGeneric"><text>' + $safeTitle + '</text><text>' + $safeBody + '</text></binding></visual></toast>'
        $doc = New-Object Windows.Data.Xml.Dom.XmlDocument
        $doc.LoadXml($xml)
        $toast = New-Object Windows.UI.Notifications.ToastNotification $doc
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($aumid).Show($toast)
        return $true
    } catch {
        return $false
    }
}
function Show-Notice {
    param([string]$Title, [string]$Text, [string]$Kind = 'info')
    $mode = Get-SoundMode
    if ($mode -eq 'system') {
        $icon = switch ($Kind) { 'warn' { 'Warning' } 'error' { 'Error' } 'ask' { 'Question' } default { 'Information' } }
        [void][System.Windows.Forms.MessageBox]::Show($Text, $Title, 'OK', $icon)
        return
    }
    if ($mode -eq 'soft') { Play-SoftChime }
    $prefix = switch ($Kind) { 'warn' { '注意：' } 'error' { '错误：' } 'ask' { '确认：' } default { '' } }
    [void][System.Windows.Forms.MessageBox]::Show($Text, ($prefix + $Title), 'OK', 'None')
}
function Ensure-SettingsServer {
    # Keep the settings server (fixed port 47650) alive while the tray runs, so
    # the extension can always open the tray settings through /open. The server
    # is started hidden without a browser and with no idle timeout; it exits on
    # its own a few seconds after this tray process is gone (-ParentPid).
    if ($script:PreviewMode) { return }
    $tcp = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $ar = $tcp.BeginConnect('127.0.0.1', 47650, $null, $null)
        $connected = $ar.AsyncWaitHandle.WaitOne(500)
        if ($connected) { return }
    } catch {
    } finally {
        if ($tcp) { try { $tcp.Close() } catch { } }
    }
    $srv = Get-BiliScriptPath -Name 'settings-server.ps1' -Root $Root
    if (-not (Test-Path -LiteralPath $srv)) { return }
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    try {
        $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $srv + '" -NoBrowser -IdleMinutes 0 -ParentPid ' + [string]$PID
        Start-Process -FilePath $ps -ArgumentList $argLine -WindowStyle Hidden | Out-Null
        try { Write-AppLog -Cfg $Cfg -Root $Root -Level info -Message ('settings server ensured (persistent while tray runs) trayPid=' + [string]$PID) } catch { }
    } catch {
        try { Write-AppLog -Cfg $Cfg -Root $Root -Level warn -Message ('settings server ensure failed: ' + $_.Exception.Message) } catch { }
    }
}

function Open-SettingsGui {
    param([string]$Section = '')
    # Settings now live in a local web page (loopback only). The tiny server
    # opens the browser and exits on its own after an idle period, so nothing
    # has to be tracked here.
    $srv = Get-BiliScriptPath -Name 'settings-server.ps1' -Root $Root
    if (Test-Path $srv) {
        $sp = New-Object System.Diagnostics.ProcessStartInfo
        $sp.FileName = $env:SystemRoot + '\System32\WindowsPowerShell\v1.0\powershell.exe'
        $sp.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $srv + '"'
        if ($Section) { $sp.Arguments = $sp.Arguments + ' -Section ' + $Section }
        $sp.WorkingDirectory = $Root
        $sp.UseShellExecute = $false
        [void][System.Diagnostics.Process]::Start($sp)
        return
    }
    # The launcher's name is non-ASCII, so never hardcode it: a script read
    # under the ANSI code page would look for "B鍗拌薄.exe" and Start-Process
    # would throw "cannot run this command: the system cannot find the file".
    # Pick the biggest exe that is not the uninstaller (those carry a dash).
    $exe = Get-ChildItem $Root -Filter '*.exe' -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notlike '*-*' } |
        Sort-Object Length -Descending |
        Select-Object -First 1
    if ($exe) {
        # Launch without the shell: Start-Process goes through Explorer, which
        # raises "the publisher could not be verified" for an unsigned exe and
        # turns a cancelled prompt into "the operation was canceled by the user".
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe.FullName
        $psi.Arguments = '-settings'
        $psi.WorkingDirectory = $Root
        $psi.UseShellExecute = $false
        [void][System.Diagnostics.Process]::Start($psi)
        return
    }
    Show-Notice $MenuSettings ('找不到启动器：' + (Get-BiliScriptPath -Name 'setup.ps1' -Root $Root)) 'warn'
    Start-ScriptVisible 'setup.ps1'
}

function Open-HelpDoc {
    $candidates = @(
        (Join-Path $Root 'docs\能力说明.md'),
        (Join-Path $Root 'docs\README.md'),
        (Join-Path $Root 'README.md')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) {
            $name = [System.IO.Path]::GetFileName($c)
            # Clicking help twice must reuse the window that is already open
            # instead of stacking a second Notepad on top of the first.
            $open = @(Get-Process notepad -ErrorAction SilentlyContinue |
                      Where-Object { $_.MainWindowTitle -and $_.MainWindowTitle.Contains($name) })
            if ($open.Count -eq 0) { Start-Process notepad.exe $c }
            return
        }
    }
    Start-Process explorer.exe (Join-Path $Root 'docs')
}

function Invoke-ScriptCaptured {
    # Menu items that report a result (update check) run hidden and end in a
    # dialog: a bare console full of script output is unreadable for the user.
    param([string]$Script, [string]$Title, [string]$Extra = '')
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ps
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + (Get-BiliScriptPath -Name $Script -Root $Root) + '"'
    if ($Extra) { $psi.Arguments = $psi.Arguments + ' ' + $Extra }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $Root
    $p = [System.Diagnostics.Process]::Start($psi)
    $stdout = $p.StandardOutput.ReadToEnd()
    $stderr = $p.StandardError.ReadToEnd()
    $p.WaitForExit()
    $text = (($stdout + "`r`n" + $stderr) -split "`r?`n" | Where-Object { $_.Trim() }) -join "`r`n"
    if (-not $text) { $text = '（脚本没有输出）' }
    $kind = if ($p.ExitCode -eq 0) { 'info' } else { 'warn' }
    Show-Notice $Title $text $kind
}

function Open-LatestLog {
    $latest = $null
    if (Test-Path -LiteralPath $LogDir) {
        $latest = Get-ChildItem -LiteralPath $LogDir -Filter *.log -File -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
    }
    if ($latest) { Start-Process notepad.exe $latest.FullName }
    else { Show-Notice $MenuLog $NoLog 'info' }
}

function Invoke-Safe {
    # A tray menu click used to raise an unhandled CmdletInvocationException and
    # pop the .NET "JIT debugging" dialog. Swallow it, log it, tell the user.
    param([scriptblock]$Action, [string]$What)
    try { & $Action }
    catch {
        $msg = $_.Exception.Message
        Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message ('tray action failed [' + $What + ']: ' + $msg)
        Show-Notice $What $msg 'error'
    }
}

function Get-ExtensionSource {
    # Where the release package keeps the unpacked extension. A missing folder is
    # a packaging problem, never a crash: callers show a warning and stop.
    foreach ($p in @((Join-Path $Root '扩展\bili-impression'), (Join-Path $Root 'release\bili-impression'))) {
        if (Test-Path -LiteralPath (Join-Path $p 'manifest.json')) { return $p }
    }
    return $null
}
function Get-ExtensionTarget {
    return (Join-Path $DataRoot '扩展\bili-impression')
}
function Test-ExtensionInstalled {
    # A loaded unpacked extension creates Local Extension Settings\<id>; the id is
    # pinned by manifest.key, so it survives rebuilds and reloads.
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    foreach ($ud in @((Join-Path $local 'Google\Chrome\User Data'), (Join-Path $local 'Microsoft\Edge\User Data'))) {
        if (-not (Test-Path -LiteralPath $ud)) { continue }
        foreach ($profile in @(Get-ChildItem -LiteralPath $ud -Directory -ErrorAction SilentlyContinue)) {
            if ($profile.Name -ne 'Default' -and $profile.Name -notlike 'Profile *') { continue }
            if (Test-Path -LiteralPath (Join-Path $profile.FullName 'Local Extension Settings\mmmmlaojoakhcpcndgkmeafpeklpcefp')) { return $true }
            if (Test-Path -LiteralPath (Join-Path $profile.FullName 'Extensions\mmmmlaojoakhcpcndgkmeafpeklpcefp')) { return $true }
        }
    }
    return $false
}
function Update-ExtMenu {
    try {
        if (Test-ExtensionInstalled) {
            $miExt.Text = $MenuExtOk
            $miExt.ToolTipText = '扩展已安装；点击打开浏览器扩展管理页'
        } else {
            $miExt.Text = $MenuExt
            $miExt.ToolTipText = '首次安装后需要手动加载一次扩展：开发者模式 → 加载已解压的扩展程序'
        }
    } catch { }
}
function Open-ExtensionsPage {
    $cands = @(
        (Join-Path ${env:ProgramFiles} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
        (Join-Path ${env:ProgramFiles} 'Microsoft\Edge\Application\msedge.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe')
    )
    foreach ($exe in $cands) {
        if (-not $exe -or -not (Test-Path -LiteralPath $exe)) { continue }
        $url = if ($exe -like '*msedge*') { 'edge://extensions/' } else { 'chrome://extensions/' }
        try { Start-Process -FilePath $exe -ArgumentList $url; return $true } catch { return $false }
    }
    return $false
}
function Start-InstallExtension {
    $target = Get-ExtensionTarget
    if (-not (Test-Path -LiteralPath (Join-Path $target 'manifest.json'))) {
        $src = Get-ExtensionSource
        if (-not $src) {
            Show-Notice $MenuExt ('发布包没有带扩展文件夹。请把 bili-impression 放到：' + (Join-Path $Root '扩展\bili-impression') + '，再试一次。') 'warn'
            return
        }
        $parent = Split-Path -Parent $target
        if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
        Copy-Item -LiteralPath $src -Destination $target -Recurse -Force
    }
    $opened = Open-ExtensionsPage
    $steps = "安装浏览器扩展（只需一次）：`n`n1. 在打开的扩展管理页右上角打开「开发者模式」；`n2. 点「加载已解压的扩展程序」；`n3. 选择这个文件夹：`n$target`n`n"
    if ($opened) { $steps += '4. 加载后重开浏览器标签页，扩展会自动接管已打开的视频页。' }
    else { $steps += '没有找到 Edge/Chrome。请手动打开浏览器访问 chrome://extensions/ 或 edge://extensions/ 后按上面步骤加载。' }
    try { Set-Clipboard -Value $target } catch { }
    $steps += "`n`n路径已复制到剪贴板。"
    Show-Notice $MenuExt $steps 'info'
}

$miLogin.add_Click({ Invoke-Safe { Start-Login } $MenuLogin })
$miExt.add_Click({
    Invoke-Safe {
        if (Test-ExtensionInstalled) { [void](Open-ExtensionsPage) }
        else { Start-InstallExtension }
    } $MenuExt
})
$miFav.add_Click({ Invoke-Safe { Start-Run 'fav' } $MenuFav })
$miFollow.add_Click({ Invoke-Safe { Start-Run 'follow' } $MenuFollow })
$miReport.add_Click({ Invoke-Safe { Start-ScriptVisible 'report.ps1' } $MenuReport })
$miShare.add_Click({ Invoke-Safe { Start-ShareCard } $MenuShare })
$miBackup.add_Click({ Invoke-Safe { Start-Run 'backup' } $MenuBackup })
$miCold.add_Click({ Invoke-Safe { Start-Run 'cold' } $MenuCold })
$miData.add_Click({ Invoke-Safe { Show-DataPopup } $MenuData })
$miWatch.add_Click({ Invoke-Safe { Open-SettingsGui -Section 'watch' } $MenuWatch })
$miOpen.add_Click({
    Invoke-Safe {
        if (-not (Test-Path -LiteralPath $DataRoot)) { New-Item -ItemType Directory -Path $DataRoot -Force | Out-Null }
        Start-Process explorer.exe $DataRoot
    } $MenuOpen
})
$miLog.add_Click({ Invoke-Safe { Open-LatestLog } $MenuLog })
$miHelp.add_Click({ Invoke-Safe { Open-HelpDoc } $MenuHelp })
$miSettings.add_Click({ Invoke-Safe { Open-SettingsGui } $MenuSettings })
$miUpdate.add_Click({
    Invoke-Safe {
        if (-not (Test-Path (Join-Path $Root 'version.json'))) {
            Show-Notice $MenuUpdate '缺少 version.json，无法检查更新。' 'warn'
            return
        }
        Invoke-ScriptCaptured 'check-update.ps1' $MenuUpdate
    } $MenuUpdate
})
$miExit.add_Click({
    Stop-ArchiveBridge
    try { Write-AppLog -Cfg $Cfg -Root $Root -Level info -Message 'tray exit' } catch { }
    Close-BiliCard
    $tray.Visible = $false
    [System.Windows.Forms.Application]::Exit()
})
# Double-click now opens the data card; the log moved into the menu where it is
# a deliberate choice rather than an accident of double-clicking.
$tray.add_DoubleClick({ Invoke-Safe { Show-DataPopup } $MenuData })
$tray.add_BalloonTipClicked({ Invoke-Safe { Open-SettingsGui -Section 'watch' } $MenuWatch })

# The floating card must never sit on top of the tray menu or fight the icon:
# any menu open dismisses whatever card is showing, and a button press resets
# hover dwell so the card does not pop up under a click.
$context.add_Opening({
    Update-ExtMenu
    try {
        Close-BiliCard
        $script:hoverAt = $null
        $script:hoverOutAt = $null
    } catch { }
})
$tray.add_MouseDown({
    try {
        $script:hoverAt = $null
        $script:hoverOutAt = $null
    } catch { }
})

# --- hover: rest the pointer on the icon for 400 ms to open the card ---------
# NotifyIcon has no leave event, so the card closes once the pointer has been
# outside the notification area for 2 s.
if (-not ('TrayHit' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public class TrayHit {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct NID { public uint cbSize; public IntPtr hWnd; public uint uID; public Guid guidItem; }
    [DllImport("user32.dll", CharSet = CharSet.Auto)] public static extern IntPtr FindWindow(string cls, string win);
    [DllImport("user32.dll", CharSet = CharSet.Auto)] public static extern IntPtr FindWindowEx(IntPtr parent, IntPtr child, string cls, string win);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("shell32.dll")] public static extern int Shell_NotifyIconGetRect(ref NID id, out RECT rect);
}
"@
}

# Exact own-icon rect first (Shell_NotifyIconGetRect): the tray cluster also
# holds other applications' icons, and hovering any of those must not open us.
function Get-TrayIconRect {
    try {
        $win = $null
        $fld = [System.Windows.Forms.NotifyIcon].GetField('window', [System.Reflection.BindingFlags]'NonPublic,Instance')
        if ($fld) { $win = $fld.GetValue($tray) }
        if ($win -and $win.Handle -ne [IntPtr]::Zero) {
            $id = New-Object TrayHit+NID
            $id.cbSize = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf($id)
            $id.hWnd = $win.Handle
            $id.uID = 1
            $id.guidItem = [Guid]::Empty
            $r = New-Object TrayHit+RECT
            if ([TrayHit]::Shell_NotifyIconGetRect([ref]$id, [ref]$r) -eq 0) {
                return [pscustomobject]@{ Left = $r.Left; Top = $r.Top; Right = $r.Right; Bottom = $r.Bottom }
            }
        }
    } catch { }
    return $null
}
function Get-TrayArea {
    try {
        $tb = [TrayHit]::FindWindow('Shell_TrayWnd', $null)
        if ($tb -eq [IntPtr]::Zero) { return $null }
        $h = [TrayHit]::FindWindowEx($tb, [IntPtr]::Zero, 'TrayNotifyWnd', $null)
        if ($h -eq [IntPtr]::Zero) { $h = $tb }
        $r = New-Object TrayHit+RECT
        if (-not [TrayHit]::GetWindowRect($h, [ref]$r)) { return $null }
        return [pscustomobject]@{ Left = $r.Left; Top = $r.Top; Right = $r.Right; Bottom = $r.Bottom }
    } catch { return $null }
}
$script:hoverAt = $null
$script:hoverOutAt = $null
try {
    $probe = Get-TrayIconRect
    $probeText = 'null'
    if ($probe) { $probeText = ('{0},{1},{2},{3}' -f $probe.Left, $probe.Top, $probe.Right, $probe.Bottom) }
    Write-AppLog -Cfg $Cfg -Root $Root -Level debug -Message ('tray icon rect=' + $probeText)
} catch { }
$tray.add_MouseMove({
    try {
        if ($script:popup -and -not $script:popup.IsDisposed) { return }
        if (-not $script:hoverAt) { $script:hoverAt = Get-Date }
    } catch { }
})

function Start-Login {
    if (-not $AllowLogin) {
        Show-Notice $MenuLogin '分发模式未启用登录态（config.json AllowLogin=false）。' 'error'
        return
    }
    # First-run path: open the dedicated Edge window for the QR login. The
    # collector closes that window once the login is detected; the tray only
    # has to say what is happening and log the action.
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $collector = Get-BiliScriptPath -Name 'collect.ps1' -Root $Root
    if (-not (Test-Path $collector)) {
        Show-Notice $MenuLogin 'collect.ps1 缺失，无法登录。' 'error'
        return
    }
    Start-Process -FilePath $ps -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $collector + '"'), '-Login'
    ) | Out-Null
    Write-AppLog -Cfg $Cfg -Root $Root -Level info -Message 'tray action: collect -Login'
    try {
        $tray.ShowBalloonTip(6000, 'B印象', '已打开登录窗口，请用手机 B 站 App 扫码；登录成功后窗口会自动关闭。', [System.Windows.Forms.ToolTipIcon]::Info)
    } catch { }
}

function Start-Run {
    param([string]$Mode)

    # Say why a click did nothing. Two jobs at once fight over the same browser
    # profile, so the second is refused by run-task -- silently, until now.
    $st = Get-Status
    if ($st -and [string]$st.state -eq 'running') {
        $live = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
                  Where-Object { $_.CommandLine -and $_.CommandLine -like '*run-task.ps1*' })
        if ($live.Count -gt 0) {
            $busyLabel = Get-ModeLabel ([string]$st.mode)
            if (-not $busyLabel) { $busyLabel = '任务' }
            $wantLabel = Get-ModeLabel $Mode
            $elapsed = Get-ElapsedText ([string]$st.started)
            $head = '当前正在执行：' + $busyLabel
            if ($elapsed) { $head = $head + '（已用 ' + $elapsed + '）' }
            if ([string]$st.mode -eq $Mode) {
                $tail = '这一项已经在跑了，等它结束就好。'
            } else {
                $tail = '同时跑两个会争抢同一个浏览器配置，所以「' + $wantLabel + '」没有启动。请等它结束后再点。'
            }
            $msg = @($head, '', $tail) -join [Environment]::NewLine
            Show-Notice '任务已在运行' $msg 'warn'
            if (-not ($script:popup -and -not $script:popup.IsDisposed)) { Show-DataPopup -Auto }
            return
        }
    }

    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $runner = Get-BiliScriptPath -Name 'run-task.ps1' -Root $Root
    Write-AppLog -Cfg $Cfg -Root $Root -Level info -Message ('tray action: run-task -Mode ' + $Mode)
    Start-Process -FilePath $ps -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $runner + '"'), '-Mode', $Mode
    ) | Out-Null
    Start-Sleep -Milliseconds 800
    Update-Tray
    # Show progress immediately rather than waiting for the next poll.
    if (-not ($script:popup -and -not $script:popup.IsDisposed)) { Show-DataPopup -Auto }
}

$statusTimer = New-Object System.Windows.Forms.Timer
$statusTimer.Interval = 5000
$statusTimer.add_Tick({ Update-Tray })
$statusTimer.Start()

# --- in-tray scheduler (durable core) ----------------------------------------
# The tray is just the host. lib\kernel.ps1 persists due occurrences, launch
# intent, process identity, retry/backoff and one-worker-per-lane rules in
# kernel-state.json. The old automation-state.json is imported once on first
# run; existing run-task.ps1 invocation stays the worker.
function Invoke-AutoTick {
    # Preview modes (-PopupPreview / -PreviewSeconds) only eyeball the card. They
    # must never tick the scheduler, launch a worker, or touch kernel state.
    if ($script:PreviewMode) { return }
    try { Ensure-ArchiveBridge } catch {
        try { Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message ('archive bridge supervisor failed: ' + $_.Exception.Message) } catch { }
    }
    try { Ensure-SettingsServer } catch { }
    try {
        $tick = Invoke-BiliKernelTick -Root $Root -Config $Cfg -LogDir $LogDir -Now (Get-Date)
        if ($tick.Busy) { return }
        foreach ($ev in @($tick.Events)) {
            $level = if ($ev.type -match 'failed|lost|warning') { 'warn' } else { 'info' }
            $msg = 'kernel: ' + [string]$ev.type
            if ($ev.PSObject.Properties['mode'] -and $ev.mode) { $msg = $msg + ' mode=' + [string]$ev.mode }
            if ($ev.PSObject.Properties['message'] -and $ev.message) { $msg = $msg + ' ' + [string]$ev.message }
            Write-AppLog -Cfg $Cfg -Root $Root -Level $level -Message $msg
        }
        foreach ($run in @($tick.Launched)) {
            Write-AppLog -Cfg $Cfg -Root $Root -Level info -Message ('tray schedule: run-task -Mode ' + [string]$run.mode + ' pid=' + [string]$run.pid + ' run=' + [string]$run.runId)
        }
    } catch {
        try { Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message ('kernel tick failed: ' + $_.Exception.Message) } catch { }
    }
}
$autoTimer = New-Object System.Windows.Forms.Timer
$autoTimer.Interval = 60000
$autoTimer.add_Tick({ Invoke-AutoTick })
$autoTimer.Start()
Invoke-AutoTick

# --- comment watch: balloon once per new "gone" event -----------------------
$WatchDirName = '评论监控'
if ($Cfg.Dirs -and $Cfg.Dirs.Watch) { $WatchDirName = [string]$Cfg.Dirs.Watch }
$script:watchSeen = @{}
$watchTimer = New-Object System.Windows.Forms.Timer
$watchTimer.Interval = 15000
$watchTimer.add_Tick({
    try {
        $dir = Join-Path $DataRoot $WatchDirName
        if (-not (Test-Path $dir)) { return }
        foreach ($f in @(Get-ChildItem $dir -Recurse -Filter 'state.json' -File -ErrorAction SilentlyContinue)) {
            $st = $null
            try { $st = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { continue }
            if (-not $st) { continue }
            $key = [string]$st.bvid
            $last = [string]$st.lastGoneAt
            if (-not $last) { continue }
            if (-not $script:watchSeen.ContainsKey($key)) { $script:watchSeen[$key] = $last; continue }
            if ($script:watchSeen[$key] -ne $last) {
                $script:watchSeen[$key] = $last
                if ($st.running) {
                    $n = @($st.recentGone).Count
                    $tray.ShowBalloonTip(8000, 'B印象 · 评论监控', ('检测到评论消失：' + [string]$st.title + '（最近 ' + $n + ' 条）'), [System.Windows.Forms.ToolTipIcon]::Warning)
                }
            }
        }
    } catch { }
})
$watchTimer.Start()

if (-not $NoAnimation) {
    $animTimer = New-Object System.Windows.Forms.Timer
    $animTimer.Interval = $FrameDelayMs
    $animTimer.add_Tick({
        if ($script:frames.Count -lt 2) { return }
        $script:frameIdx = ($script:frameIdx + 1) % $script:frames.Count
        $tray.Icon = $script:frames[$script:frameIdx]
    })
    $animTimer.Start()
}

# A failure that ended before this tray started is history, not news: without
# this seed, every restart pops a "采集失败" box about an old run.
$stSeed = Get-Status
if ($stSeed) { $script:lastFailStamp = [string]$stSeed.started }

Update-Tray

$hoverTimer = New-Object System.Windows.Forms.Timer
$hoverTimer.Interval = 150
$hoverTimer.add_Tick({
    try {
        # Never pop over the context menu. A held mouse button cancels hover dwell
        # and dismisses an existing hover card (auto/manual cards are left alone).
        if ($context -and $context.Visible) { $script:hoverAt = $null; $script:hoverOutAt = $null; return }
        if ([System.Windows.Forms.Control]::MouseButtons -ne [System.Windows.Forms.MouseButtons]::None) {
            $script:hoverAt = $null
            if ($script:cardMode -eq 'hover') { Close-BiliCard }
            return
        }
        $rect = Get-TrayIconRect
        $pt = [System.Windows.Forms.Cursor]::Position
        $inside = $false
        if ($rect) {
            $pad = 6
            $inside = ($pt.X -ge ($rect.Left - $pad) -and $pt.X -le ($rect.Right + $pad) -and
                       $pt.Y -ge ($rect.Top - $pad) -and $pt.Y -le ($rect.Bottom + $pad))
        }
        # The card itself is part of the hover target, otherwise moving onto it
        # to read would immediately dismiss it.
        if (-not $inside -and $script:popup -and -not $script:popup.IsDisposed -and $script:cardMode -eq 'hover') {
            try {
                $pb = $script:popup.Bounds
                if ($pt.X -ge $pb.Left -and $pt.X -le $pb.Right -and $pt.Y -ge $pb.Top -and $pt.Y -le $pb.Bottom) { $inside = $true }
            } catch { }
        }
        if (-not $inside) {
            $script:hoverAt = $null
            if ($script:popup -and -not $script:popup.IsDisposed -and $script:cardMode -eq 'hover') {
                if (-not $script:hoverOutAt) { $script:hoverOutAt = Get-Date }
                elseif (((Get-Date) - $script:hoverOutAt).TotalMilliseconds -ge 700) {
                    $script:hoverOutAt = $null
                    Close-BiliCard
                }
            }
        } else {
            $script:hoverOutAt = $null
            if (-not ($script:popup -and -not $script:popup.IsDisposed)) {
                if (-not $script:hoverAt) { $script:hoverAt = Get-Date }
                elseif (((Get-Date) - $script:hoverAt).TotalMilliseconds -ge 400) {
                    $script:hoverAt = $null
                    Show-DataPopup -Hover
                }
            }
        }
    } catch { }
})
$hoverTimer.Start()
$form = New-Object System.Windows.Forms.Form
$form.ShowInTaskbar = $false
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized
$form.Opacity = 0
$form.Width = 1
$form.Height = 1

# -PopupPreview: show the card immediately. Used to eyeball the layout and to
# take a screenshot without a human clicking the tray icon.
# Re-run the state check now that every function exists: a job that was
# already running when the tray started must still pop the card.
Update-Tray

if ($PopupPreview) { Show-DataPopup }
if ($MenuPreview) { $context.Show([System.Windows.Forms.Cursor]::Position) }
if ($PreviewSeconds -gt 0) {
    $script:globalPreviewTimer = New-Object System.Windows.Forms.Timer
    $script:globalPreviewTimer.Interval = ($PreviewSeconds * 1000)
    $script:globalPreviewTimer.add_Tick({ [System.Windows.Forms.Application]::Exit() })
    $script:globalPreviewTimer.Start()
}

[System.Windows.Forms.Application]::Run($form)
Stop-ArchiveBridge
$statusTimer.Stop()
$tray.Visible = $false
$tray.Dispose()
