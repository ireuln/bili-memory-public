$ErrorActionPreference = 'Stop'
# Resolve the repo root from this script's location: a hard-coded absolute path
# would leak the developer's home directory into the repo (the pre-publish
# scanner blocks that on purpose).
$proj = Split-Path -Parent $PSScriptRoot
$path = Join-Path $proj 'scripts\tray.ps1'
$fnsPath = Join-Path $proj 'tools\popup-wpf-fns.ps1'
$t = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
$newFns = [System.IO.File]::ReadAllText($fnsPath, [System.Text.Encoding]::UTF8)

if ($t -notmatch 'function Show-DataPopupGdi') {
    $t = $t.Replace('function Show-DataPopup {', 'function Show-DataPopupGdi {')
}
if ($t -notmatch 'function Show-DataPopupWpf') {
    $t = $t.Replace('function Show-DataPopupGdi {', $newFns + "`r`n`r`nfunction Show-DataPopupGdi {")
}
$t = $t.Replace('$script:popup.Invalidate()', 'if ($script:popupUpdate) { & $script:popupUpdate } else { $script:popup.Invalidate() }')
$t = $t.Replace('$script:popup = $null', '$script:popup = $null; $script:popupUpdate = $null')

[System.IO.File]::WriteAllText($path, $t, (New-Object System.Text.UTF8Encoding($true)))
Write-Output ('patched: ' + $path + '  bytes=' + (Get-Item $path).Length)
