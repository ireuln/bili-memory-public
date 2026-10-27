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

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tray.ps1
    ... -File .\tray.ps1 -NoAnimation
#>
[CmdletBinding()]
param(
    [switch]$NoAnimation,
    [int]$FrameCount = 12,
    [int]$FrameDelayMs = 90
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$Root = Split-Path -Parent $PSCommandPath
$Cfg = [System.IO.File]::ReadAllText((Join-Path $Root 'config.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$StatusFile = Join-Path $Root 'status.json'
$DataRoot = [string]$Cfg.DataRoot
$LogDir = Join-Path $DataRoot $Cfg.Dirs.Log

$L = $Cfg.Tray
function Lbl { param([string]$Key, [string]$Fallback) if ($L -and $L.PSObject.Properties[$Key]) { return [string]$L.PSObject.Properties[$Key].Value } return $Fallback }

$TxtOk = Lbl 'okPrefix' 'Bili archive'
$TxtRunning = Lbl 'running' 'running'
$TxtFail = Lbl 'failed' 'failed'
$TxtUnknown = Lbl 'unknown' 'not run yet'
$MenuHistory = Lbl 'menuHistory' 'Collect history now'
$MenuFav = Lbl 'menuFav' 'Collect favorites now'
$MenuBackup = Lbl 'menuBackup' 'Backup now'
$MenuOpen = Lbl 'menuOpen' 'Open archive folder'
$MenuLog = Lbl 'menuLog' 'Open latest log'
$MenuExit = Lbl 'menuExit' 'Exit'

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

$context = New-Object System.Windows.Forms.ContextMenuStrip
$miHistory = $context.Items.Add($MenuHistory)
$miFav = $context.Items.Add($MenuFav)
$miBackup = $context.Items.Add($MenuBackup)
[void]$context.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
$miOpen = $context.Items.Add($MenuOpen)
$miLog = $context.Items.Add($MenuLog)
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

function Update-Tray {
    $s = Get-Status
    if (-not $s) { Set-TrayColor 'grey' ($TxtOk + ': ' + $TxtUnknown); return }
    $state = [string]$s.state
    if ($state -eq 'running') {
        Set-TrayColor 'amber' ($TxtOk + ': ' + $TxtRunning)
    } elseif ($state -eq 'ok') {
        Set-TrayColor 'green' ($TxtOk + ': OK ' + [string]$s.ended)
    } else {
        Set-TrayColor 'red' ($TxtOk + ': ' + $TxtFail + ' ' + [string]$s.ended)
    }
}

$miHistory.add_Click({ Start-Run 'history' })
$miFav.add_Click({ Start-Run 'fav' })
$miBackup.add_Click({ Start-Run 'backup' })
$miOpen.add_Click({ Start-Process explorer.exe $DataRoot })
$miLog.add_Click({
    $latest = Get-ChildItem $LogDir -Filter *.log -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($latest) { Start-Process notepad.exe $latest.FullName } else { [System.Windows.Forms.MessageBox]::Show('no log yet') | Out-Null }
})
$miExit.add_Click({ $tray.Visible = $false; [System.Windows.Forms.Application]::Exit() })
$tray.add_DoubleClick({
    $latest = Get-ChildItem $LogDir -Filter *.log -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($latest) { Start-Process notepad.exe $latest.FullName }
})

function Start-Run {
    param([string]$Mode)
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $runner = Join-Path $Root 'run-task.ps1'
    Start-Process -FilePath $ps -WindowStyle Hidden -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $runner + '"'), '-Mode', $Mode
    ) | Out-Null
    Start-Sleep -Milliseconds 800
    Update-Tray
}

$statusTimer = New-Object System.Windows.Forms.Timer
$statusTimer.Interval = 15000
$statusTimer.add_Tick({ Update-Tray })
$statusTimer.Start()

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

Update-Tray

$form = New-Object System.Windows.Forms.Form
$form.ShowInTaskbar = $false
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.WindowState = [System.Windows.Forms.FormWindowState]::Minimized
$form.Opacity = 0
$form.Width = 1
$form.Height = 1

[System.Windows.Forms.Application]::Run($form)
$statusTimer.Stop()
$tray.Visible = $false
$tray.Dispose()
