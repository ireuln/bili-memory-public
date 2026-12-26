#requires -version 5.1
<#
  Test entry point. Windows ships Pester 3.4, so this runs with zero install.

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\tests\run.ps1

  Exit codes: 0 all pass (or Pester unavailable -> skip), 1 failures.
  ASCII-only on purpose: the product targets Windows PowerShell 5.1.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

# Launched directly from a PowerShell 7 host (Start-Process), PSModulePath can
# start with PS7 module roots, and then 5.1 cannot autoload cmdlets such as
# Get-FileHash. Put the 5.1 roots back at the front (same guard as run-task.ps1).
if ($env:PSModulePath -notlike ('*' + (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules') + '*')) {
    $env:PSModulePath = (Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules') + ';' + (Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules') + ';' + $env:PSModulePath
}
$pester = Get-Module -ListAvailable Pester | Sort-Object Version -Descending | Select-Object -First 1
if (-not $pester) {
    Write-Host 'SKIP: Pester is not installed (Windows ships 3.4; this should not happen).'
    exit 0
}

Import-Module Pester -ErrorAction Stop
$script = Join-Path $PSScriptRoot 'lib.tests.ps1'
if (-not (Test-Path $script)) { Write-Host ('missing: ' + $script); exit 2 }

$required = @('lib.tests.ps1', 'preset.tests.ps1', 'signals.tests.ps1', 'ai-index.tests.ps1')
foreach ($req in $required) {
    $reqPath = Join-Path $PSScriptRoot $req
    if (-not (Test-Path -LiteralPath $reqPath)) { Write-Host ('missing required test file: ' + $req); exit 2 }
}

$scripts = @($script, (Join-Path $PSScriptRoot 'updyn.tests.ps1'), (Join-Path $PSScriptRoot 'revisit.tests.ps1'), (Join-Path $PSScriptRoot 'eval.tests.ps1'), (Join-Path $PSScriptRoot 'preset.tests.ps1'), (Join-Path $PSScriptRoot 'signals.tests.ps1'), (Join-Path $PSScriptRoot 'ai-index.tests.ps1'), (Join-Path $PSScriptRoot 'deleted-list.tests.ps1'), (Join-Path $PSScriptRoot 'card.tests.ps1'), (Join-Path $PSScriptRoot 'runlock.tests.ps1'), (Join-Path $PSScriptRoot 'kernel.tests.ps1'), (Join-Path $PSScriptRoot 'kernel-health.tests.ps1'), (Join-Path $PSScriptRoot 'kernel-tray-adapter.tests.ps1'), (Join-Path $PSScriptRoot 'archive-bridge.tests.ps1'), (Join-Path $PSScriptRoot 'run-task-lock.integration.ps1'), (Join-Path $PSScriptRoot 'settings-insights.tests.ps1')) | Where-Object { Test-Path -LiteralPath $_ }
$passed = 0
$failed = 0
$skipped = 0
foreach ($s in $scripts) {
    $r = Invoke-Pester -Script $s -PassThru
    $passed += $r.PassedCount
    $failed += $r.FailedCount
    $skipped += $r.SkippedCount
}
Write-Host ('Pester ' + $pester.Version + ': passed ' + $passed + ' / failed ' + $failed + ' / skipped ' + $skipped)
if ($failed -gt 0) { exit 1 }
exit 0
