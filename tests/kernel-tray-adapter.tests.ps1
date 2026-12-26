#requires -version 5.1
# Test the pure tray adapter helpers without launching WinForms or a tray icon.
# ASCII-only for Windows PowerShell 5.1.

$adapterRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $adapterRoot 'lib\kernel.ps1')
. (Join-Path $adapterRoot 'lib\kernel-health.ps1')
$trayPath = Join-Path $adapterRoot 'scripts\tray.ps1'
$trayText = [System.IO.File]::ReadAllText($trayPath, [System.Text.Encoding]::UTF8)
$tokens = $null
$parseErrors = $null
$trayAst = [System.Management.Automation.Language.Parser]::ParseInput($trayText, [ref]$tokens, [ref]$parseErrors)
$defs = @{}
foreach ($fn in @($trayAst.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true))) {
    if ($fn.Name -in @('Get-KernelHealthSnapshot', 'Get-KernelAlertBody', 'Get-KernelTooltip')) {
        $defs[$fn.Name] = $fn.Extent.Text
    }
}

Describe 'tray kernel health adapter' {
    It 'parses the real tray and loads the health projection' {
        @($parseErrors).Count | Should Be 0
        $trayText.Contains("lib\kernel-health.ps1") | Should Be $true
        $trayText.Contains('Get-BiliKernelSummary') | Should Be $true
        $trayText.Contains('lastKernelAlertKey') | Should Be $true
        $trayText.Contains('shouldNotify') | Should Be $true
        @($defs.Keys).Count | Should Be 3
        foreach ($name in @($defs.Keys)) { Invoke-Expression $defs[$name] }
    }

    It 'reads a fresh kernel summary through the tray snapshot helper' {
        foreach ($name in @($defs.Keys)) { Invoke-Expression $defs[$name] }
        $temp = Join-Path ([System.IO.Path]::GetTempPath()) ('bili-health-adapter-' + [guid]::NewGuid().ToString('N'))
        [void][System.IO.Directory]::CreateDirectory($temp)
        try {
            $Root = $temp
            $missing = Get-KernelHealthSnapshot
            [string]$missing.Level | Should Be 'missing'
            $null = Invoke-BiliKernelTick -Root $temp -Config @{ Automation = @{}; Schedule = @{}; Kernel = @{} } -Now ([datetime]'2026-12-20 03:00:00')
            $fresh = Get-KernelHealthSnapshot
            [string]$fresh.Level | Should Be 'ok'
        } finally {
            Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'formats bounded alert text and distinct warning/error tooltips' {
        foreach ($name in @($defs.Keys)) { Invoke-Expression $defs[$name] }
        $failed = [pscustomobject]@{ mode = 'history'; state = 'failed'; lastError = 'timeout after 240 minutes'; lastFailureAt = '2026-12-20T04:00:00+08:00'; deferredCount = 0 }
        $summary = [pscustomobject]@{ overall = 'attention'; attention = @($failed); degradedReason = $null; recoveredFromBackup = $false }
        $health = Get-BiliKernelHealthView -Summary $summary
        $body = Get-KernelAlertBody -Health $health
        $body.Length | Should BeLessThan 221
        $body | Should Match 'history'
        $body | Should Match 'timeout after 240 minutes'
        $errorTip = Get-KernelTooltip -Health $health
        $pending = [pscustomobject]@{ mode = 'backup'; state = 'pending'; lastError = 'busy'; lastFailureAt = $null; deferredCount = 1 }
        $warningHealth = Get-BiliKernelHealthView -Summary ([pscustomobject]@{ overall = 'attention'; attention = @($pending); degradedReason = $null; recoveredFromBackup = $false })
        $warningTip = Get-KernelTooltip -Health $warningHealth
        $errorTip | Should Match '1'
        $warningTip | Should Match '1'
        $errorTip | Should Not BeExactly $warningTip
        [string]$health.Severity | Should Be 'error'
    }
}
