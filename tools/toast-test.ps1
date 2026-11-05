#requires -version 5.1
<#
  toast-test.ps1 - verify a desktop PowerShell process can raise a Windows toast.

  A Win32/console process needs an AppUserModelID before Windows shows its
  toast, so this script:
    1. registers HKCU\Software\Classes\AppUserModelId\<id> (reversible)
    2. builds a small toast with the WinRT API (no module, no dependency)
    3. shows it, then tries to read it back from the notification history
    4. -Remove deletes the registration again

  Example:
    powershell -File tools\toast-test.ps1
    powershell -File tools\toast-test.ps1 -Remove
#>
param(
    [string]$AppId = 'Bimpression.ToastTest',
    [string]$Title = 'B印象 · 测试通知',
    [string]$Body = '如果你看到这条，说明桌面 Toast 通道可用。',
    [switch]$Remove,
    [switch]$NoShow
)
$ErrorActionPreference = 'Stop'

$regPath = 'HKCU:\Software\Classes\AppUserModelId\' + $AppId

if ($Remove) {
    if (Test-Path $regPath) { Remove-Item $regPath -Recurse -Force; Write-Host ('removed ' + $regPath) }
    else { Write-Host ('not present: ' + $regPath) }
    exit 0
}

New-Item -Path $regPath -Force | Out-Null
New-ItemProperty -Path $regPath -Name 'DisplayName' -Value 'B印象' -PropertyType String -Force | Out-Null
Write-Host ('registered ' + $regPath)

if ($NoShow) { exit 0 }

Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
$null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]

$xml = @"
<toast activationType="foreground" launch="toast-test">
  <visual>
    <binding template="ToastGeneric">
      <text>$Title</text>
      <text>$Body</text>
    </binding>
  </visual>
</toast>
"@
$doc = New-Object Windows.Data.Xml.Dom.XmlDocument
$doc.LoadXml($xml)
$toast = New-Object Windows.UI.Notifications.ToastNotification $doc
$notifier = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($AppId)
$notifier.Show($toast)
Write-Host 'toast shown'

try {
    $hist = [Windows.UI.Notifications.ToastNotificationManager]::History.GetHistory($AppId)
    Write-Host ('history count: ' + @($hist).Count)
} catch {
    Write-Host ('history read skipped: ' + $_.Exception.Message)
}