#requires -version 5.1
<#
  popup-wpf-demo.ps1 - static WPF mock of the tray data card.

  Purpose: compare a XAML layout against the current GDI-painted popup before
  committing to the rewrite. No data access, no tray integration.

    powershell -File tools\popup-wpf-demo.ps1 -Screenshot out.png
    powershell -File tools\popup-wpf-demo.ps1 -PreviewSeconds 8
#>
param(
    [int]$PreviewSeconds = 0,
    [string]$Screenshot = ''
)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent"
        ShowInTaskbar="False" Topmost="True" ResizeMode="NoResize"
        Width="400" Height="252" UseLayoutRounding="True"
        FontFamily="Microsoft YaHei UI">
  <Border x:Name="Card" CornerRadius="12" Background="#F21A132A" BorderBrush="#3AFB7299" BorderThickness="1">
    <Border.Effect>
      <DropShadowEffect BlurRadius="18" ShadowDepth="2" Opacity="0.5" Color="#000000"/>
    </Border.Effect>
    <Grid Margin="16,12,16,12">
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
        <RowDefinition Height="Auto"/>
      </Grid.RowDefinitions>

      <Grid Grid.Row="0">
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Ellipse Width="8" Height="8" Fill="#3AB05C" VerticalAlignment="Center"/>
          <TextBlock Text="数据速览" FontSize="13.5" FontWeight="SemiBold" Foreground="#E6E0F0" Margin="8,0,0,0"/>
        </StackPanel>
        <TextBlock Text="×" FontSize="16" Foreground="#9A92B5" HorizontalAlignment="Right" VerticalAlignment="Top"/>
      </Grid>

      <Border Grid.Row="1" Background="#263AB05C" BorderBrush="#803AB05C" BorderThickness="1" CornerRadius="8" Padding="12,8" Margin="0,10,0,0">
        <Grid>
          <StackPanel Orientation="Horizontal">
            <Ellipse Width="9" Height="9" Fill="#3AB05C" VerticalAlignment="Center"/>
            <TextBlock Text="上次成功：观看记录" Foreground="#E6E0F0" FontSize="12" FontWeight="SemiBold" Margin="8,0,0,0"/>
          </StackPanel>
          <TextBlock Text="18:15" Foreground="#E6E0F0" FontSize="12" FontWeight="SemiBold" HorizontalAlignment="Right"/>
        </Grid>
      </Border>

      <Grid Grid.Row="2" Margin="0,14,0,0">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/><ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>
        <StackPanel Grid.Row="0" Grid.Column="0">
          <TextBlock Text="累计观看" FontSize="10.5" Foreground="#9A92B5"/>
          <TextBlock Text="123,456" FontSize="22" FontWeight="Bold" Foreground="#F2EDF8" Margin="0,1,0,0"/>
        </StackPanel>
        <StackPanel Grid.Row="0" Grid.Column="1">
          <TextBlock Text="本月" FontSize="10.5" Foreground="#9A92B5"/>
          <TextBlock Text="2,068" FontSize="22" FontWeight="Bold" Foreground="#F2EDF8" Margin="0,1,0,0"/>
        </StackPanel>
        <StackPanel Grid.Row="1" Grid.Column="0" Margin="0,6,0,0">
          <TextBlock Text="收藏" FontSize="10.5" Foreground="#9A92B5"/>
          <TextBlock Text="14,044" FontSize="22" FontWeight="Bold" Foreground="#F2EDF8" Margin="0,1,0,0"/>
        </StackPanel>
        <StackPanel Grid.Row="1" Grid.Column="1" Margin="0,6,0,0">
          <TextBlock Text="失效" FontSize="10.5" Foreground="#9A92B5"/>
          <TextBlock Text="2,088" FontSize="22" FontWeight="Bold" Foreground="#F2EDF8" Margin="0,1,0,0"/>
        </StackPanel>
      </Grid>

      <Border Grid.Row="3" Height="1" Background="#2A2338" Margin="0,12,0,0"/>

      <Grid Grid.Row="4" Margin="0,8,0,0">
        <TextBlock Text="上次 11-05 18:15" FontSize="11" Foreground="#9A92B5"/>
        <TextBlock Text="下次 11-06 04:00" FontSize="11" Foreground="#9A92B5" HorizontalAlignment="Right"/>
      </Grid>

      <TextBlock Grid.Row="5" Text="近 7 天 571 条 · 5 天有活动" FontSize="11" Foreground="#6E6685" Margin="0,3,0,0"/>
    </Grid>
  </Border>
</Window>
'@

$reader = [System.Xml.XmlReader]::Create([System.IO.StringReader]::new($xaml))
$win = [Windows.Markup.XamlReader]::Load($reader)
$win.Opacity = 0
$win.Show()
$win.UpdateLayout()

$wa = [System.Windows.SystemParameters]::WorkArea
$win.Left = $wa.Right - $win.Width - 12
$win.Top = $wa.Bottom - $win.Height - 12
$win.Opacity = 1

if ($Screenshot) {
    # Render the visual tree directly so the shot does not depend on the desktop
    # being on screen (the DWM blur is not part of this bitmap).
    $win.Dispatcher.Invoke([action]{}, [System.Windows.Threading.DispatcherPriority]::Render)
    $w = [int]$win.Width
    $h = [int]$win.Height
    $rtb = New-Object System.Windows.Media.Imaging.RenderTargetBitmap($w, $h, 96, 96, [System.Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($win.Content)
    $enc = New-Object System.Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([System.Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $fs = [System.IO.File]::Create($Screenshot)
    $enc.Save($fs)
    $fs.Close()
    Write-Host ('screenshot: ' + $Screenshot)
    $win.Close()
    exit 0
}

if ($PreviewSeconds -gt 0) {
    $timer = New-Object System.Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds($PreviewSeconds)
    $timer.add_Tick({ $timer.Stop(); $win.Close() })
    $timer.Start()
    [void]$win.ShowDialog()
    exit 0
}

[void]$win.ShowDialog()
