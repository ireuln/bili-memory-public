# ---------------------------------------------------------------- data popup
# Hover / auto cards must never steal focus from the app the user is working in.
# A plain topmost WinForms.Form activates on Show() and on click; this subclass
# overrides ShowWithoutActivation and adds WS_EX_NOACTIVATE + WS_EX_TOOLWINDOW.
if (-not ('BiliCardForm' -as [type])) {
    Add-Type -ReferencedAssemblies @('System.Windows.Forms', 'System.Drawing') -TypeDefinition @'
using System.Windows.Forms;
public class BiliCardForm : Form {
    public bool NoActivate = false;
    protected override bool ShowWithoutActivation { get { return NoActivate; } }
    protected override CreateParams CreateParams {
        get {
            CreateParams cp = base.CreateParams;
            cp.ExStyle |= 0x00000080;
            if (NoActivate) { cp.ExStyle |= 0x08000000; }
            return cp;
        }
    }
}
'@
}

function Get-CfgDir {
    param([string]$Key, [string]$Fallback)
    if ($Cfg.Dirs -and $Cfg.Dirs.PSObject.Properties[$Key]) { return [string]$Cfg.Dirs.PSObject.Properties[$Key].Value }
    return $Fallback
}

function Get-DirBytes {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return [int64]0 }
    $sum = (Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum
    if (-not $sum) { return [int64]0 }
    return [int64]$sum
}

function Get-ArchiveSnapshot {
    # Cheap on purpose: the popup must appear instantly. It counts with regex
    # instead of parsing every line as JSON, and it skips any jsonl that is not
    # named YYYY-MM (稍后观看.jsonl has no view_at and used to inflate numbers).
    $snap = [pscustomobject]@{
        Watch = 0; WatchMonth = 0; Watch7 = 0; ActiveDays7 = 0; Today = 0
        Fav = 0; FavInvalid = 0
        Bytes = [int64]0
        State = 'unknown'; Ended = ''; LastMode = ''
    }
    $histDir = Join-Path $DataRoot (Get-CfgDir 'History' '观看记录')
    $favDir = Join-Path $DataRoot (Get-CfgDir 'Fav' '收藏备份')
    $coverDir = Join-Path $DataRoot (Get-CfgDir 'Cover' '封面图')
    $monthKey = (Get-Date).ToString('yyyy-MM')
    $weekAgo = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - 7 * 86400
    $todayStart = [int64](((Get-Date).Date.ToUniversalTime() - [datetime]'1970-01-01').TotalSeconds)
    $days = @{}
    if (Test-Path -LiteralPath $histDir) {
        foreach ($f in (Get-ChildItem -LiteralPath $histDir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)) {
            if ($f.Name -notmatch '^\d{4}-\d{2}\.jsonl$') { continue }
            $text = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8)
            $n = 0
            foreach ($m in [regex]::Matches($text, '"view_at"\s*:\s*(\d+)')) {
                $n++
                $t = [int64]$m.Groups[1].Value
                if ($t -ge $todayStart) { $snap.Today++ }
                if ($t -ge $weekAgo) {
                    $snap.Watch7++
                    $days[[math]::Floor($t / 86400)] = 1
                }
            }
            $snap.Watch += $n
            if ($f.BaseName -eq $monthKey) { $snap.WatchMonth = $n }
        }
    }
    $snap.ActiveDays7 = $days.Count
    $masterName = '收藏总表.jsonl'
    if ($Cfg.Text -and $Cfg.Text.masterFile) { $masterName = [string]$Cfg.Text.masterFile }
    $master = Join-Path $favDir $masterName
    if (Test-Path -LiteralPath $master) {
        $t = [System.IO.File]::ReadAllText($master, [System.Text.Encoding]::UTF8)
        $snap.Fav = ([regex]::Matches($t, '"folder_id"\s*:')).Count
        $snap.FavInvalid = ([regex]::Matches($t, '"invalid"\s*:\s*true')).Count
    }
    $snap.Bytes = (Get-DirBytes $histDir) + (Get-DirBytes $favDir) + (Get-DirBytes $coverDir)
    $s = Get-Status
    if ($s) { $snap.State = [string]$s.state; $snap.Ended = [string]$s.ended }
    $lr = Join-Path $DataRoot 'last-result.json'
    if (Test-Path -LiteralPath $lr) {
        try { $snap.LastMode = [string]([System.IO.File]::ReadAllText($lr, [System.Text.Encoding]::UTF8) | ConvertFrom-Json).mode } catch { }
    }
    return $snap
}

function New-RoundedPath {
    param([System.Drawing.RectangleF]$Rect, [single]$Radius)
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $Radius * 2
    $p.AddArc($Rect.X, $Rect.Y, $d, $d, 180, 90)
    $p.AddArc(($Rect.Right - $d), $Rect.Y, $d, $d, 270, 90)
    $p.AddArc(($Rect.Right - $d), ($Rect.Bottom - $d), $d, $d, 0, 90)
    $p.AddArc($Rect.X, ($Rect.Bottom - $d), $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

function Get-StateColor {
    switch ($script:popupState) {
        'ok' { return [System.Drawing.Color]::FromArgb(58, 176, 92) }
        'running' { return [System.Drawing.Color]::FromArgb(240, 176, 32) }
        'fail' { return [System.Drawing.Color]::FromArgb(224, 62, 74) }
        default { return [System.Drawing.Color]::FromArgb(150, 146, 164) }
    }
}

function Update-CardVisual {
    # One guarded entry point for every repaint; a malformed status file must
    # never bubble out of a WinForms timer event and take the tray down.
    if (-not $script:popupUpdate) { return }
    try { & $script:popupUpdate }
    catch { try { Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message ('card update failed: ' + $_.Exception.Message) } catch { } }
}

function Close-BiliCard {
    $f = $script:popup
    if ($f -and -not $f.IsDisposed) {
        try { $f.Close() } catch { }
    }
}

function Set-CardLayout {
    # Resize the rounded card while keeping its bottom edge anchored so extra
    # running-job bands grow upward instead of pushing the card off screen.
    param($Form, [int]$NewHeight)
    if (-not $Form -or $Form.IsDisposed -or $NewHeight -le 0) { return }
    $oldH = [int]$Form.Height
    if ($NewHeight -eq $oldH) { return }
    $oldTop = [int]$Form.Top
    $fw = [single]$Form.Width
    $fh = [single]$NewHeight
    $rect = New-Object System.Drawing.RectangleF -ArgumentList @([single]0, [single]0, $fw, $fh)
    $gp = New-RoundedPath -Rect $rect -Radius 10
    $newRegion = New-Object System.Drawing.Region -ArgumentList $gp
    $gp.Dispose()
    $oldRegion = $Form.Region
    $Form.Region = $newRegion
    if ($oldRegion) { try { $oldRegion.Dispose() } catch { } }
    $script:cardRegion = $newRegion
    $Form.Height = $NewHeight
    $newTop = $oldTop - ($NewHeight - $oldH)
    try {
        $wa = [System.Windows.Forms.Screen]::FromControl($Form).WorkingArea
        if ($newTop -lt $wa.Top + 8) { $newTop = $wa.Top + 8 }
        if ($newTop + $NewHeight -gt $wa.Bottom - 8) { $newTop = $wa.Bottom - $NewHeight - 8 }
    } catch { }
    $Form.Top = $newTop
}

function Get-CardScreen {
    # Prefer the monitor that owns our tray icon (multi-monitor correctness);
    # fall back to the monitor under the pointer when the icon rect is unknown.
    $anchor = $null
    if (Get-Command Get-TrayIconRect -ErrorAction SilentlyContinue) {
        try { $anchor = Get-TrayIconRect } catch { $anchor = $null }
    }
    if ($anchor -and $anchor.Width -gt 0 -and $anchor.Height -gt 0) {
        try {
            $ar = New-Object System.Drawing.Rectangle -ArgumentList @([int]$anchor.Left, [int]$anchor.Top, [int]$anchor.Width, [int]$anchor.Height)
            return [System.Windows.Forms.Screen]::FromRectangle($ar)
        } catch { }
    }
    return [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position)
}

function Start-PopupTimer {
    # Only ticks while the card is open and a job is running (plus the short
    # grace period of an auto card). State is mode-aware:
    #   auto   - read-only card shown when a job starts; closes 4 s after jobs end
    #   hover  - read-only card on hover; closed by tray.ps1 hover logic
    #   manual - interactive card; stays until close button / Esc / click-away / toggle
    if ($script:popupTimer) { return }
    $script:popupTimer = New-Object System.Windows.Forms.Timer
    $script:popupTimer.Interval = 1000
    $script:popupTimer.add_Tick({
        $form = $script:popup
        if (-not $form -or $form.IsDisposed) {
            if ($script:popupTimer) { try { $script:popupTimer.Stop() } catch { }; try { $script:popupTimer.Dispose() } catch { }; $script:popupTimer = $null }
            return
        }
        try {
            $st = Get-Status
            # Rescanning processes costs a WMI round trip; once every 5 s is plenty.
            $script:jobScanTick = ([int]$script:jobScanTick + 1) % 5
            if ($script:jobScanTick -eq 0 -or $null -eq $script:jobs) { $script:jobs = @(Get-RunningJobs) }
            $liveJobs = @($script:jobs)
            # status.json can stay "running" after a wrapper dies. Update-Tray
            # records whether a real run-task process exists (runAlive=false);
            # never let that stale stamp keep an auto card open forever.
            $running = ($liveJobs.Count -gt 0 -or ($st -and [string]$st.state -eq 'running' -and $script:runAlive -ne $false))
            if ($liveJobs.Count -ne $script:popupJobCount) {
                Set-CardLayout -Form $form -NewHeight (Get-PopupHeight $liveJobs.Count)
                $script:popupJobCount = $liveJobs.Count
            }
            if ($running) {
                $script:popupWasRunning = $true
                $script:popupCloseAt = $null
                if ($script:jobScanTick -eq 0) {
                    try { $script:popupSnap = Get-ArchiveSnapshot } catch { }
                }
                Update-CardVisual
                return
            }
            if ($script:cardMode -eq 'auto') {
                if ($script:popupWasRunning) {
                    $script:popupWasRunning = $false
                    $script:popupCloseAt = (Get-Date).AddSeconds(4)
                } elseif (-not $script:popupCloseAt) {
                    # auto card opened while the job was already finishing
                    $script:popupCloseAt = (Get-Date).AddSeconds(4)
                }
                Update-CardVisual
                if ((Get-Date) -gt $script:popupCloseAt) { Close-BiliCard; return }
                return
            }
            # manual/hover card: show the final state once, then stop ticking.
            # Update-Tray calls Start-PopupTimer again when another job starts.
            Update-CardVisual
            if ($script:popupTimer) { try { $script:popupTimer.Stop() } catch { }; try { $script:popupTimer.Dispose() } catch { }; $script:popupTimer = $null }
        } catch {
            try { Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message ('card timer failed: ' + $_.Exception.Message) } catch { }
        }
    })
    $script:popupTimer.Start()
}

function Get-RunningJobs {
    # Ground truth from the OS: every live run-task process, with the mode it
    # was started in. status.json only ever describes one job, so with two
    # groups running it is not enough to tell them apart.
    $jobs = New-Object System.Collections.ArrayList
    try {
        foreach ($proc in (Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue)) {
            if (-not $proc.CommandLine) { continue }
            if ($proc.CommandLine -notlike '*run-task.ps1*') { continue }
            $m = [regex]::Match($proc.CommandLine, '-Mode\s+(\w+)')
            $modeName = 'task'
            if ($m.Success) { $modeName = $m.Groups[1].Value }
            [void]$jobs.Add([pscustomobject]@{ Mode = $modeName; Started = $proc.CreationDate; Pid = $proc.ProcessId })
        }
    } catch { }
    return @($jobs)
}

function Get-CardFlag {
    # Card switches live in config.Tray.Card; a missing key keeps the default so
    # older configs show the recently-first layout without any migration.
    param([string]$Key, [bool]$Default = $true)
    if ($Cfg -and $Cfg.PSObject.Properties['Tray'] -and $Cfg.Tray) {
        $card = $Cfg.Tray.PSObject.Properties['Card']
        if ($card -and $card.Value) {
            $p = $card.Value.PSObject.Properties[$Key]
            if ($p -and $null -ne $p.Value) { return [bool]$p.Value }
        }
    }
    return $Default
}

function Get-PopupHeight {
    param([int]$JobCount)
    # one band is the base layout; each extra running job adds a band
    # 246 leaves room for the live status band and both footer rows; the old
    # 222 clipped NextText and the rotating line at 100% scaling.
    $rows = [math]::Min($JobCount, 3)
    if ($rows -lt 1) { return 246 }
    return 246 + 38 * ($rows - 1)
}

function Get-ModeLabel {
    param([string]$Mode)
    switch ($Mode) {
        'history' { return '观看记录' }
        'fav' { return '收藏夹' }
        'follow' { return '关注分组' }
        'backup' { return '完整备份' }
        'cold' { return '冷备份' }
        default { return '' }
    }
}

function Get-ElapsedText {
    # 'mm:ss' under an hour, 'h:mm:ss' above it; empty when the stamp is unusable.
    param([string]$Started)
    if (-not $Started) { return '' }
    try {
        $t0 = [datetime]::ParseExact($Started, 'yyyy-MM-dd HH:mm:ss', $null)
        $span = (Get-Date) - $t0
        if ($span.TotalSeconds -lt 0) { return '' }
        if ($span.TotalHours -ge 1) { return ('{0}:{1:00}:{2:00}' -f [int]$span.TotalHours, $span.Minutes, $span.Seconds) }
        return ('{0:00}:{1:00}' -f [int]$span.TotalMinutes, $span.Seconds)
    } catch { return '' }
}

function Get-ShortTime {
    param([string]$Stamp)
    if (-not $Stamp) { return '' }
    try { return ([datetime]::ParseExact($Stamp, 'yyyy-MM-dd HH:mm:ss', $null)).ToString('HH:mm') } catch { return '' }
}

function Get-PopupPalette {
    # Same tokens as build\src\Theme.cs: the card follows the Windows light/dark
    # setting instead of being permanently dark.
    $dark = $true
    try {
        $k = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -ErrorAction SilentlyContinue
        if ($k -and $null -ne $k.AppsUseLightTheme) { $dark = ([int]$k.AppsUseLightTheme -eq 0) }
    } catch { }
    if ($dark) {
        return [pscustomobject]@{
            Card = [System.Drawing.Color]::FromArgb(22, 27, 34)
            Title = [System.Drawing.Color]::FromArgb(230, 237, 243)
            Label = [System.Drawing.Color]::FromArgb(139, 148, 158)
            Num = [System.Drawing.Color]::FromArgb(240, 246, 252)
            Dim = [System.Drawing.Color]::FromArgb(139, 148, 158)
            Rule = [System.Drawing.Color]::FromArgb(48, 54, 61)
            Dark = $true
        }
    }
    return [pscustomobject]@{
        Card = [System.Drawing.Color]::White
        Title = [System.Drawing.Color]::FromArgb(31, 35, 40)
        Label = [System.Drawing.Color]::FromArgb(110, 118, 129)
        Num = [System.Drawing.Color]::FromArgb(15, 23, 42)
        Dim = [System.Drawing.Color]::FromArgb(140, 146, 158)
        Rule = [System.Drawing.Color]::FromArgb(225, 228, 234)
        Dark = $false
    }
}

function New-WpfBrush {
    param([System.Drawing.Color]$Color, [int]$Alpha = 255)
    return [System.Windows.Media.SolidColorBrush]::new([System.Windows.Media.Color]::FromArgb($Alpha, $Color.R, $Color.G, $Color.B))
}

function New-PopupView {
    # XAML shell for the data card. Data is pushed in by Update-PopupView, so the
    # layout stays declarative and adding a row does not touch drawing code.
    $xaml = @'
<Grid xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
      xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
      Background="Transparent" TextElement.FontFamily="Microsoft YaHei UI">
  <Grid Margin="16,12,16,12">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>
    <Grid Grid.Row="0">
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <Ellipse x:Name="StatusDot" Width="8" Height="8" VerticalAlignment="Center"/>
        <TextBlock x:Name="TitleText" Text="数据速览" FontSize="13.5" FontWeight="SemiBold" Margin="8,0,0,0"/>
      </StackPanel>
      <TextBlock x:Name="CloseBtn" Text="×" FontSize="16" HorizontalAlignment="Right"
                 VerticalAlignment="Top" Cursor="Hand" Background="Transparent" Padding="8,0,2,2"/>
    </Grid>
    <StackPanel x:Name="BandPanel" Grid.Row="1" Orientation="Vertical"/>
    <Grid Grid.Row="2" Margin="0,14,0,0">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="*"/><ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>
      <StackPanel Grid.Row="0" Grid.Column="0">
        <TextBlock x:Name="L1" Text="累计观看" FontSize="10.5"/>
        <TextBlock x:Name="V1" Text="—" FontSize="22" FontWeight="Bold" Margin="0,1,0,0"/>
      </StackPanel>
      <StackPanel Grid.Row="0" Grid.Column="1">
        <TextBlock x:Name="L2" Text="本月" FontSize="10.5"/>
        <TextBlock x:Name="V2" Text="—" FontSize="22" FontWeight="Bold" Margin="0,1,0,0"/>
      </StackPanel>
      <StackPanel Grid.Row="1" Grid.Column="0" Margin="0,6,0,0">
        <TextBlock x:Name="L3" Text="收藏" FontSize="10.5"/>
        <TextBlock x:Name="V3" Text="—" FontSize="22" FontWeight="Bold" Margin="0,1,0,0"/>
      </StackPanel>
      <StackPanel Grid.Row="1" Grid.Column="1" Margin="0,6,0,0">
        <TextBlock x:Name="L4" Text="失效" FontSize="10.5"/>
        <TextBlock x:Name="V4" Text="—" FontSize="22" FontWeight="Bold" Margin="0,1,0,0"/>
      </StackPanel>
    </Grid>
    <Border x:Name="RuleLine" Grid.Row="3" Height="1" Margin="0,12,0,0"/>
    <Grid Grid.Row="4" Margin="0,8,0,0">
      <TextBlock x:Name="LastText" Text="上次 未运行" FontSize="11"/>
      <TextBlock x:Name="NextText" FontSize="11" HorizontalAlignment="Right"/>
    </Grid>
    <TextBlock x:Name="RotText" Grid.Row="5" FontSize="11" Margin="0,3,0,0"/>
  </Grid>
</Grid>
'@
    $reader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($xaml))
    return [Windows.Markup.XamlReader]::Load($reader)
}

function Update-PopupView {
    param($Root, $Snap, $Jobs, [string]$NextText)
    if (-not $Root -or -not $Snap) { return }
    $pal = Get-PopupPalette
    $s = $Snap
    $Root.Background = New-WpfBrush $pal.Card

    $Root.FindName('TitleText').Foreground = New-WpfBrush $pal.Title
    $Root.FindName('CloseBtn').Foreground = New-WpfBrush $pal.Dim

    $liveState = 'unknown'
    $bands = @()
    $st = Get-Status
    if (@($Jobs).Count -gt 0) {
        $liveState = 'running'
        foreach ($j in (@($Jobs) | Select-Object -First 3)) {
            $verb = '正在采集'
            if ($j.Mode -eq 'backup' -or $j.Mode -eq 'cold') { $verb = '正在备份' }
            $jobStart = ''
            try { $jobStart = $j.Started.ToString('yyyy-MM-dd HH:mm:ss') } catch { }
            $bands += @{ Color = [System.Drawing.Color]::FromArgb(240, 176, 32); Title = ($verb + '：' + (Get-ModeLabel $j.Mode)); Right = ('已用 ' + (Get-ElapsedText $jobStart)) }
        }
    }
    if ($bands.Count -eq 0) {
        if ($st) {
            $modeLabel = Get-ModeLabel ([string]$st.mode)
            switch ([string]$st.state) {
                'running' {
                    $liveState = 'fail'
                    $bands += @{ Color = [System.Drawing.Color]::FromArgb(224, 62, 74); Title = '上次运行未正常结束'; Right = '' }
                }
                'ok' {
                    $liveState = 'ok'
                    $bTitle = '上次成功'
                    if ($modeLabel) { $bTitle = '上次成功：' + $modeLabel }
                    $bands += @{ Color = [System.Drawing.Color]::FromArgb(58, 176, 92); Title = $bTitle; Right = (Get-ShortTime ([string]$st.ended)) }
                }
                default {
                    $liveState = 'fail'
                    $bands += @{ Color = [System.Drawing.Color]::FromArgb(224, 62, 74); Title = $TxtFail; Right = (Get-ShortTime ([string]$st.ended)) }
                }
            }
        } else {
            $bands += @{ Color = [System.Drawing.Color]::FromArgb(150, 146, 164); Title = $TxtUnknown; Right = '' }
        }
    }
    $script:popupState = $liveState
    $accent = $bands[0].Color
    $Root.FindName('StatusDot').Fill = New-WpfBrush $accent

    $panel = $Root.FindName('BandPanel')
    $panel.Children.Clear()
    foreach ($b in $bands) {
        $border = New-Object System.Windows.Controls.Border
        $border.CornerRadius = [System.Windows.CornerRadius]::new(8)
        $border.Padding = [System.Windows.Thickness]::new(12, 8, 12, 8)
        $border.Margin = [System.Windows.Thickness]::new(0, 6, 0, 0)
        $border.Background = New-WpfBrush $b.Color 38
        $border.BorderBrush = New-WpfBrush $b.Color 130
        $border.BorderThickness = [System.Windows.Thickness]::new(1)
        $grid = New-Object System.Windows.Controls.Grid
        $sp = New-Object System.Windows.Controls.StackPanel
        $sp.Orientation = 'Horizontal'
        $dot = New-Object System.Windows.Shapes.Ellipse
        $dot.Width = 9
        $dot.Height = 9
        $dot.Fill = New-WpfBrush $b.Color
        $dot.VerticalAlignment = 'Center'
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = [string]$b.Title
        $tb.FontSize = 12
        $tb.FontWeight = 'SemiBold'
        $tb.Margin = [System.Windows.Thickness]::new(8, 0, 0, 0)
        $tb.VerticalAlignment = 'Center'
        $tb.Foreground = New-WpfBrush $pal.Title
        $sp.Children.Add($dot)
        $sp.Children.Add($tb)
        $grid.Children.Add($sp)
        if ($b.Right) {
            $rt = New-Object System.Windows.Controls.TextBlock
            $rt.Text = [string]$b.Right
            $rt.FontSize = 12
            $rt.FontWeight = 'SemiBold'
            $rt.HorizontalAlignment = 'Right'
            $rt.VerticalAlignment = 'Center'
            $rt.Foreground = New-WpfBrush $pal.Title
            $grid.Children.Add($rt)
        }
        $border.Child = $grid
        $panel.Children.Add($border)
    }

    $labelBrush = New-WpfBrush $pal.Label
    $numBrush = New-WpfBrush $pal.Num
    foreach ($n in @('L1', 'L2', 'L3', 'L4')) { $Root.FindName($n).Foreground = $labelBrush }
    foreach ($n in @('V1', 'V2', 'V3', 'V4')) { $Root.FindName($n).Foreground = $numBrush }
    # Recently-first by default: today and the last 7 days lead; totals follow.
    $items = @()
    if (Get-CardFlag 'ShowToday' $true) { $items += @{ L = '今天新增'; V = ('{0:N0}' -f $s.Today) } }
    if (Get-CardFlag 'ShowWeek' $true) { $items += @{ L = '近 7 天'; V = ('{0:N0}' -f $s.Watch7) } }
    if (Get-CardFlag 'ShowMonth' $false) { $items += @{ L = '本月'; V = ('{0:N0}' -f $s.WatchMonth) } }
    if (Get-CardFlag 'ShowFav' $true) { $items += @{ L = '收藏'; V = ('{0:N0}' -f $s.Fav) } }
    if (Get-CardFlag 'ShowInvalid' $true) { $items += @{ L = '失效'; V = ('{0:N0}' -f $s.FavInvalid) } }
    while ($items.Count -lt 4) { $items += @{ L = ''; V = '' } }
    for ($i = 0; $i -lt 4; $i++) {
        $Root.FindName('L' + ($i + 1)).Text = [string]$items[$i].L
        $Root.FindName('V' + ($i + 1)).Text = [string]$items[$i].V
    }

    $Root.FindName('RuleLine').Background = New-WpfBrush $pal.Rule

    $lastText = '上次 未运行'
    if ($st -and [string]$st.state -eq 'running' -and $st.started) {
        try { $lastText = '开始 ' + ([datetime]::ParseExact([string]$st.started, 'yyyy-MM-dd HH:mm:ss', $null)).ToString('MM-dd HH:mm') } catch { }
    } elseif ($st) {
        try { $lastText = '上次 ' + ([datetime]::ParseExact([string]$st.ended, 'yyyy-MM-dd HH:mm:ss', $null)).ToString('MM-dd HH:mm') } catch { }
    }
    $Root.FindName('LastText').Text = $lastText
    $Root.FindName('LastText').Foreground = New-WpfBrush $pal.Label
    $nextLine = if ($NextText) { '下次 ' + $NextText } else { '' }
    $Root.FindName('NextText').Text = $nextLine
    $Root.FindName('NextText').Foreground = New-WpfBrush $pal.Label

    $mb = $s.Bytes / 1MB
    if ($mb -ge 1024) { $sizeText = '{0:N1} GB' -f ($mb / 1024) }
    elseif ($mb -ge 10) { $sizeText = '{0:N0} MB' -f $mb }
    elseif ($mb -ge 1) { $sizeText = '{0:N1} MB' -f $mb }
    else { $sizeText = '{0:N0} KB' -f ($s.Bytes / 1KB) }
    $favRate = 0.0
    if ($s.Fav -gt 0) { $favRate = [double]$s.FavInvalid / [double]$s.Fav }
    $rotate = @(
        ('近 7 天 {0:N0} 条 · {1} 天有活动' -f $s.Watch7, $s.ActiveDays7),
        ('归档 {0}' -f $sizeText),
        ('失效 {0:N0} 条（占收藏 {1:P0}）' -f $s.FavInvalid, $favRate),
        ('下次自动采集 {0}' -f $(if ($NextText) { $NextText } else { '未注册' }))
    )
    $rot = 0
    try { $rot = [int]([math]::Floor(((Get-Date) - $script:popupShown).TotalSeconds / 6)) % $rotate.Count } catch { $rot = 0 }
    $Root.FindName('RotText').Text = $rotate[$rot]
    $Root.FindName('RotText').Foreground = New-WpfBrush $pal.Dim
    if (-not (Get-CardFlag 'ShowStatus' $true)) {
        $Root.FindName('BandPanel').Visibility = [System.Windows.Visibility]::Collapsed
    }
    if (-not (Get-CardFlag 'ShowTimes' $true)) {
        $Root.FindName('RuleLine').Visibility = [System.Windows.Visibility]::Collapsed
        $Root.FindName('LastText').Visibility = [System.Windows.Visibility]::Collapsed
        $Root.FindName('NextText').Visibility = [System.Windows.Visibility]::Collapsed
    }
    if (-not (Get-CardFlag 'ShowRotate' $true)) {
        $Root.FindName('RotText').Visibility = [System.Windows.Visibility]::Collapsed
    }
}

function Show-DataPopup {
    # Single entry point for the floating data card.
    #   -Auto   : job started; read-only, never steals focus; ignored while any card is already open
    #   -Hover  : pointer rested on the tray icon; read-only, never steals focus; ignored while any card is open
    #   (none)  : manual click / double-click; interactive, toggles closed when already manual,
    #             and replaces a hover/auto card instead of being swallowed by it
    # The old GDI duplicate implementation (Show-DataPopupGdi) was removed: it drifted from
    # the WPF layout and kept its own stale event handlers. Failures are logged, never silently
    # swapped to a second UI.
    param([switch]$Auto, [switch]$Hover)
    try {
        $mode = if ($Auto) { 'auto' } elseif ($Hover) { 'hover' } else { 'manual' }
        $existing = $script:popup
        if ($existing -and -not $existing.IsDisposed) {
            if ($mode -ne 'manual') { return }
            $wasManual = ($script:cardMode -eq 'manual')
            Close-BiliCard
            if ($wasManual) { return }
        }
        Show-DataPopupWpf -Mode $mode
    } catch {
        try { Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message ('card open failed: ' + $_.Exception.GetType().Name + ': ' + $_.Exception.Message) } catch { }
        try {
            # Clean up a half-created form so the next click is not stuck on a broken card.
            $broken = $script:popup
            $script:popup = $null
            $script:cardMode = ''
            $script:popupUpdate = $null
            $script:popupRoot = $null
            $script:popupWasRunning = $false
            $script:popupCloseAt = $null
            if ($script:popupTimer) { try { $script:popupTimer.Stop() } catch { }; try { $script:popupTimer.Dispose() } catch { }; $script:popupTimer = $null }
            if ($script:rotTimer) { try { $script:rotTimer.Stop() } catch { }; try { $script:rotTimer.Dispose() } catch { }; $script:rotTimer = $null }
            if ($script:cardRegion) { try { $script:cardRegion.Dispose() } catch { }; $script:cardRegion = $null }
            if ($broken -and -not $broken.IsDisposed) { $broken.Dispose() }
        } catch { }
    }
}

function Show-DataPopupWpf {
    param([string]$Mode = 'manual')
    Add-Type -AssemblyName PresentationFramework, WindowsBase, WindowsFormsIntegration
    $snap = Get-ArchiveSnapshot
    $script:popupSnap = $snap
    $script:popupState = $snap.State
    $script:popupShown = Get-Date
    $script:nextRunText = ''
    try {
        $ti = Get-ScheduledTask -TaskName 'DSH-BiliHistory' -ErrorAction SilentlyContinue | Get-ScheduledTaskInfo -ErrorAction SilentlyContinue
        if ($ti -and $ti.NextRunTime) { $script:nextRunText = ([datetime]$ti.NextRunTime).ToString('MM-dd HH:mm') }
    } catch { }
    $script:jobs = @(Get-RunningJobs)
    $script:jobScanTick = 0
    $script:popupJobCount = $script:jobs.Count
    $pal = Get-PopupPalette
    $w = 400
    $h = Get-PopupHeight $script:jobs.Count

    $f = New-Object BiliCardForm
    $f.NoActivate = ($Mode -ne 'manual')
    $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $f.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $f.ShowInTaskbar = $false
    $f.TopMost = $true
    $f.Width = $w
    $f.Height = $h
    $f.BackColor = $pal.Card
    $gp = New-RoundedPath -Rect (New-Object System.Drawing.RectangleF 0, 0, $w, $h) -Radius 10
    $script:cardRegion = New-Object System.Drawing.Region -ArgumentList $gp
    $gp.Dispose()
    $f.Region = $script:cardRegion

    $scr = Get-CardScreen
    $wa = $scr.WorkingArea
    $bd = $scr.Bounds
    $margin = 12
    if ($wa.Right -lt $bd.Right) { $x = $wa.Right - $w - $margin; $y = $wa.Bottom - $h - $margin }
    elseif ($wa.Left -gt $bd.Left) { $x = $wa.Left + $margin; $y = $wa.Bottom - $h - $margin }
    elseif ($wa.Top -gt $bd.Top) { $x = $wa.Right - $w - $margin; $y = $wa.Top + $margin }
    else { $x = $wa.Right - $w - $margin; $y = $wa.Bottom - $h - $margin }
    if ($x -lt $wa.Left + 8) { $x = $wa.Left + 8 }
    if ($y -lt $wa.Top + 8) { $y = $wa.Top + 8 }
    $f.Left = $x
    $f.Top = $y

    $root = New-PopupView
    $eh = New-Object System.Windows.Forms.Integration.ElementHost
    $eh.Dock = [System.Windows.Forms.DockStyle]::Fill
    $eh.BackColor = $pal.Card
    $eh.Child = $root
    $f.Controls.Add($eh)
    $script:popupRoot = $root
    $script:popup = $f
    $script:cardMode = $Mode
    $script:popupPinned = ($Mode -ne 'hover')
    $script:popupWasRunning = $false
    $script:popupCloseAt = $null
    $script:popupUpdate = {
        if (-not $script:popupRoot -or -not $script:popupSnap) { return }
        Update-PopupView -Root $script:popupRoot -Snap $script:popupSnap -Jobs $script:jobs -NextText $script:nextRunText
    }

    # Close button: tag carries this form so a late event from an old card can
    # never close a newly opened one.
    $closeBtn = $root.FindName('CloseBtn')
    $closeBtn.Tag = $f
    $closeBtn.Add_MouseDown({
        param($sender, $e)
        try {
            if ($e -and $e.ChangedButton -and [string]$e.ChangedButton -ne 'Left') { return }
            $frm = $sender.Tag
            if ($frm -and -not $frm.IsDisposed -and [object]::ReferenceEquals($script:popup, $frm)) { Close-BiliCard }
        } catch { }
    })

    # Manual card only: clicking elsewhere dismisses it. Auto/hover cards use
    # WS_EX_NOACTIVATE and must never disappear just because focus stays elsewhere.
    $f.Add_Deactivate({
        param($sender, $e)
        try {
            if (-not [object]::ReferenceEquals($script:popup, $sender)) { return }
            if ($script:cardMode -ne 'manual') { return }
            if (((Get-Date) - $script:popupShown).TotalMilliseconds -lt 250) { return }
            Close-BiliCard
        } catch { }
    })
    $f.Add_KeyDown({
        param($sender, $e)
        try {
            if (-not $e -or $e.KeyCode -ne [System.Windows.Forms.Keys]::Escape) { return }
            if ([object]::ReferenceEquals($script:popup, $sender) -and $script:cardMode -eq 'manual') { Close-BiliCard }
        } catch { }
    })
    $f.Add_FormClosed({
        param($sender, $e)
        try {
            if (-not [object]::ReferenceEquals($script:popup, $sender)) { return }
        } catch { return }
        $script:popup = $null
        $script:cardMode = ''
        $script:popupUpdate = $null
        $script:popupRoot = $null
        $script:popupPinned = $false
        $script:popupWasRunning = $false
        $script:popupCloseAt = $null
        if ($script:popupTimer) {
            try { $script:popupTimer.Stop() } catch { }
            try { $script:popupTimer.Dispose() } catch { }
            $script:popupTimer = $null
        }
        if ($script:rotTimer) {
            try { $script:rotTimer.Stop() } catch { }
            try { $script:rotTimer.Dispose() } catch { }
            $script:rotTimer = $null
        }
        if ($script:cardRegion) {
            try { $script:cardRegion.Dispose() } catch { }
            $script:cardRegion = $null
        }
    })

    $f.Show()
    if ($Mode -eq 'manual' -and $PreviewSeconds -le 0) { try { $f.Activate() } catch { } }
    Update-CardVisual

    $rot = New-Object System.Windows.Forms.Timer
    $rot.Interval = 6000
    $rot.add_Tick({ Update-CardVisual })
    $script:rotTimer = $rot
    $rot.Start()

    $runningNow = ($script:jobs.Count -gt 0 -or ($script:popupSnap -and [string]$script:popupSnap.State -eq 'running'))
    if ($runningNow -or $Mode -eq 'auto') { Start-PopupTimer }
}


