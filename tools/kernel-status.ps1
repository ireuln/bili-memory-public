#requires -version 5.1
<#
  Read-only diagnostic for the durable tray kernel.
  It never launches workers and never writes state.
#>
[CmdletBinding()]
param(
    [string]$Root = (Split-Path -Parent $PSScriptRoot),
    [switch]$Json,
    [int]$Events = 0
)
$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\kernel.ps1')
try {
    $summary = Get-BiliKernelSummary -Root $Root
} catch {
    if ($Json) {
        [pscustomobject]@{ overall = 'corrupt'; error = $_.Exception.Message } | ConvertTo-Json -Depth 6
    } else {
        Write-Output ('CORRUPT: ' + $_.Exception.Message)
    }
    exit 2
}
if ($Json) {
    $summary | ConvertTo-Json -Depth 10
    exit 0
}
Write-Output ('overall=' + [string]$summary.overall + ' revision=' + [string]$summary.revision + ' updated=' + [string]$summary.updatedAt)
if ($summary.degradedReason) { Write-Output ('degraded: ' + [string]$summary.degradedReason) }
$parts = @()
foreach ($p in $summary.counts.PSObject.Properties) { $parts += ([string]$p.Name + '=' + [string]$p.Value) }
Write-Output ('states: ' + ($parts -join ' '))
foreach ($job in @($summary.jobs)) {
    $line = '{0,-8} {1,-10} attempts={2}/{3} defers={4}' -f [string]$job.mode, [string]$job.state, [int]$job.attempts, [int]$job.maxAttempts, [int]$job.deferredCount
    if ($job.lastError) { $line += (' error=' + [string]$job.lastError) }
    Write-Output $line
}
if ($Events -gt 0) {
    $eventsPath = Join-Path $Root 'kernel-events.jsonl'
    if (Test-Path -LiteralPath $eventsPath) {
        Write-Output '--- recent events ---'
        Get-Content -LiteralPath $eventsPath -Encoding UTF8 -Tail $Events
    }
}
exit 0
