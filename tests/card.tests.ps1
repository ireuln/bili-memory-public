#requires -version 5.1
<#
  Static and pure-helper checks for the floating data card.
  Pester 3.x syntax; no window is opened and no desktop input is sent.
  The interactive smoke for the real WinForms/WPF card is tests\card-smoke.ps1.
#>

$cardRoot = Split-Path -Parent $PSScriptRoot
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
. (Join-Path $cardRoot 'lib\card.ps1')

$trayFile = Join-Path $cardRoot 'scripts\tray.ps1'
$cardFile = Join-Path $cardRoot 'lib\card.ps1'
$trayText = [System.IO.File]::ReadAllText($trayFile, [System.Text.Encoding]::UTF8)
$cardText = [System.IO.File]::ReadAllText($cardFile, [System.Text.Encoding]::UTF8)

function Get-CardFileBytesHead {
    param([string]$Path)
    return ([System.IO.File]::ReadAllBytes($Path)[0..2] -join ',')
}

Describe 'floating data card refactor' {
    It 'parses tray.ps1 and lib\card.ps1 with no syntax errors' {
        foreach ($f in @($trayFile, $cardFile)) {
            $tokens = $null
            $errors = $null
            [void][System.Management.Automation.Language.Parser]::ParseFile($f, [ref]$tokens, [ref]$errors)
            @($errors).Count | Should Be 0
        }
    }

    It 'keeps UTF-8 BOM on both files so Windows PowerShell 5.1 reads Chinese text' {
        (Get-CardFileBytesHead $trayFile) | Should Be '239,187,191'
        (Get-CardFileBytesHead $cardFile) | Should Be '239,187,191'
    }

    It 'has one WPF card implementation owned by lib\card.ps1' {
        $trayText.Contains('Show-DataPopupGdi') | Should Be $false
        $trayText.Contains('. (Join-Path $Root ''lib\card.ps1'')') | Should Be $true
        ([regex]::Matches($cardText, 'function Show-DataPopupWpf\b')).Count | Should Be 1
        ([regex]::Matches($cardText, 'function Show-DataPopup\b')).Count | Should Be 1
        $cardText.Contains('BiliCardForm') | Should Be $true
        $cardText.Contains('ShowWithoutActivation') | Should Be $true
        $cardText.Contains('0x08000000') | Should Be $true
    }

    It 'exposes manual, hover and auto through one entry point' {
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($cardText, [ref]$null, [ref]$null)
        $fn = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Show-DataPopup' }, $true))[0]
        $null -ne $fn | Should Be $true
        $fn.Extent.Text.Contains('[switch]$Auto') | Should Be $true
        $fn.Extent.Text.Contains('[switch]$Hover') | Should Be $true
        $fn.Extent.Text.Contains("'manual'") | Should Be $true
        $fn.Extent.Text.Contains("'auto'") | Should Be $true
        $fn.Extent.Text.Contains("'hover'") | Should Be $true
    }

    It 'sizes the base card so both footer rows fit and caps running bands at three' {
        (Get-PopupHeight 0) | Should Be 246
        (Get-PopupHeight 1) | Should Be 246
        (Get-PopupHeight 2) | Should Be 284
        (Get-PopupHeight 3) | Should Be 322
        (Get-PopupHeight 99) | Should Be 322
    }

    It 'labels run modes and formats elapsed/short times without throwing' {
        # Mode labels are localized; assert their shape without embedding non-ASCII
        # literals in this Pester file (run.ps1 stays ASCII-only for PS 5.1).
        (Get-ModeLabel 'history').Length | Should BeGreaterThan 0
        (Get-ModeLabel 'backup').Length | Should BeGreaterThan 0
        (Get-ModeLabel 'backup') | Should Not Be (Get-ModeLabel 'history')
        (Get-ModeLabel 'unknown-mode') | Should Be ''
        (Get-ElapsedText '') | Should Be ''
        (Get-ElapsedText 'not-a-date') | Should Be ''
        (Get-ShortTime 'bad') | Should Be ''
    }

    It 'keeps the auto/hover/manual timer lifecycle and releases timers on close' {
        $cardText.Contains("`$script:cardMode -eq 'auto'") | Should Be $true
        $cardText.Contains('$script:popupWasRunning = $false') | Should Be $true
        $cardText.Contains('$script:popupCloseAt = (Get-Date).AddSeconds(4)') | Should Be $true
        $cardText.Contains('$script:runAlive -ne $false') | Should Be $true
        ([regex]::Matches($cardText, '\$script:popupTimer\s*=\s*\$null')).Count | Should BeGreaterThan 2
        ([regex]::Matches($cardText, '\$script:rotTimer\s*=\s*\$null')).Count | Should BeGreaterThan 1
        $cardText.Contains('$script:cardRegion = $null') | Should Be $true
    }

    It 'lets the tray re-arm the job timer from the running state, not only a transition' {
        $trayText.Contains('if ($nowRunning -and $script:popup -and -not $script:popup.IsDisposed -and (Get-Command Start-PopupTimer -ErrorAction SilentlyContinue)) {') | Should Be $true
        $trayText.Contains("`$script:cardMode -eq 'hover'") | Should Be $true
        $trayText.Contains('Close-BiliCard') | Should Be $true
    }

    It 'keeps preview modes read-only: no scheduler tick, bridge or settings-server launch' {
        $trayText.Contains("if (`$script:PreviewMode) { return }") | Should Be $true
        ([regex]::Matches($trayText, 'if \(\$script:PreviewMode\) \{ return \}')).Count | Should BeGreaterThan 1
    }
}
