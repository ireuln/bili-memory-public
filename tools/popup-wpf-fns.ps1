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
                 VerticalAlignment="Top" Cursor="Hand"/>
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
    $Root.FindName('V1').Text = ('{0:N0}' -f $s.Watch)
    $Root.FindName('V2').Text = ('{0:N0}' -f $s.WatchMonth)
    $Root.FindName('V3').Text = ('{0:N0}' -f $s.Fav)
    $Root.FindName('V4').Text = ('{0:N0}' -f $s.FavInvalid)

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
}

function Show-DataPopup {
    # WPF card first; the GDI card stays as a fallback for locked-down profiles.
    param([switch]$Auto, [switch]$Hover)
    try {
        Show-DataPopupWpf -Auto:$Auto -Hover:$Hover
    } catch {
        try { Write-AppLog -Cfg $Cfg -Root $Root -Level error -Message ('wpf popup failed, using gdi: ' + $_.Exception.Message) } catch { }
        Show-DataPopupGdi -Auto:$Auto -Hover:$Hover
    }
}

function Show-DataPopupWpf {
    param([switch]$Auto, [switch]$Hover)
    if ($script:popup -and -not $script:popup.IsDisposed) {
        if (-not $Auto) { $script:popup.Close(); return }
        $script:popup.BringToFront()
        return
    }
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
    $script:popupJobCount = $script:jobs.Count
    $pal = Get-PopupPalette
    $w = 400
    $h = Get-PopupHeight $script:jobs.Count

    $f = New-Object System.Windows.Forms.Form
    $f.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $f.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
    $f.ShowInTaskbar = $false
    $f.TopMost = $true
    $f.Width = $w
    $f.Height = $h
    $f.BackColor = $pal.Card
    $f.Region = [System.Drawing.Region]::FromPath((New-RoundedPath -Rect (New-Object System.Drawing.RectangleF 0, 0, $w, $h) -Radius 10))

    $scr = [System.Windows.Forms.Screen]::FromPoint([System.Windows.Forms.Cursor]::Position)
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
    $script:popupUpdate = { Update-PopupView -Root $script:popupRoot -Snap $script:popupSnap -Jobs $script:jobs -NextText $script:nextRunText }

    $closeBtn = $root.FindName('CloseBtn')
    $closeBtn.Add_MouseDown({ param($sender, $e) try { if ($f -and -not $f.IsDisposed) { $f.Close() } } catch { } })

    $f.Add_Deactivate({
        if ($script:popupPinned) { return }
        if ($script:popup -and (((Get-Date) - $script:popupShown).TotalMilliseconds -gt 250)) { $script:popup.Close() }
    })
    $f.Add_KeyDown({
        param($sender, $e)
        try {
            if (-not $e -or $e.KeyCode -ne [System.Windows.Forms.Keys]::Escape) { return }
            if ($sender -and -not $sender.IsDisposed) { $sender.Close() }
        } catch { }
    })
    $f.Add_FormClosed({
        $script:popup = $null
        $script:popupUpdate = $null
        $script:popupRoot = $null
        if ($script:popupTimer) { $script:popupTimer.Stop(); $script:popupTimer = $null }
        if ($script:rotTimer) { $script:rotTimer.Stop(); $script:rotTimer.Dispose(); $script:rotTimer = $null }
    })

    $script:popup = $f
    $script:popupWasRunning = $null
    $script:popupCloseAt = $null
    $script:popupPinned = $false
    if ($Auto) {
        $script:popupPinned = $true
        $script:autoUnpinAt = (Get-Date).AddSeconds(8)
    }
    $f.Show()
    if ($PreviewSeconds -le 0 -and -not $Hover) { $f.Activate() }
    & $script:popupUpdate

    $script:rotTimer = New-Object System.Windows.Forms.Timer
    $script:rotTimer.Interval = 6000
    $script:rotTimer.add_Tick({ if ($script:popup -and -not $script:popup.IsDisposed) { & $script:popupUpdate } })
    $script:rotTimer.Start()
}
