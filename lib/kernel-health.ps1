#requires -version 5.1
<#
  Pure projection from the durable kernel summary to host-facing health.
  No timers, processes, files, WinForms or user notifications live here.
  Keep ASCII-only for Windows PowerShell 5.1.
#>

function Get-BiliKernelHealthProp {
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $prop = $Object.PSObject.Properties[$Name]
    if ($prop) { return $prop.Value }
    return $null
}

function Get-BiliKernelHealthView {
    [CmdletBinding()]
    param($Summary, [string]$ReadError = '')
    if ($ReadError) {
        return [pscustomobject]@{
            Level          = 'attention'
            Severity       = 'error'
            Color          = 'red'
            Fingerprint    = 'read-error|' + $ReadError
            AlertCount     = 1
            DegradedReason = ''
            Recovered      = $false
            ReadError      = $ReadError
            Attention      = @()
        }
    }
    $overall = [string](Get-BiliKernelHealthProp $Summary 'overall')
    if (-not $Summary -or -not $overall -or $overall -eq 'missing') {
        return [pscustomobject]@{
            Level          = 'missing'
            Severity       = 'none'
            Color          = ''
            Fingerprint    = ''
            AlertCount     = 0
            DegradedReason = ''
            Recovered      = $false
            ReadError      = ''
            Attention      = @()
        }
    }
    $degraded = [string](Get-BiliKernelHealthProp $Summary 'degradedReason')
    $recovered = [bool](Get-BiliKernelHealthProp $Summary 'recoveredFromBackup')
    $recoveredWarning = [string](Get-BiliKernelHealthProp $Summary 'backupWarning')
    $items = New-Object System.Collections.Generic.List[object]
    $parts = New-Object System.Collections.Generic.List[string]
    if ($degraded) { $parts.Add('degraded=' + $degraded) }
    if ($recovered) { $parts.Add('recovered=' + $recoveredWarning) }
    $severe = ($degraded -ne '')
    foreach ($raw in @(Get-BiliKernelHealthProp $Summary 'attention')) {
        if ($null -eq $raw) { continue }
        $mode = [string](Get-BiliKernelHealthProp $raw 'mode')
        $state = [string](Get-BiliKernelHealthProp $raw 'state')
        $lastError = [string](Get-BiliKernelHealthProp $raw 'lastError')
        $lastFailureAt = [string](Get-BiliKernelHealthProp $raw 'lastFailureAt')
        $deferred = [int](Get-BiliKernelHealthProp $raw 'deferredCount')
        if ($state -eq 'failed' -or $state -eq 'blocked') { $severe = $true }
        $item = [pscustomobject]@{
            Mode          = $mode
            State         = $state
            LastError     = $lastError
            LastFailureAt = $lastFailureAt
            DeferredCount = $deferred
        }
        $items.Add($item)
        $parts.Add(($mode + '|' + $state + '|' + $lastFailureAt + '|' + $lastError + '|' + [string]$deferred))
    }
    $count = [Math]::Max($items.Count, $(if ($degraded -or $recovered) { 1 } else { 0 }))
    if ($overall -eq 'ok' -and -not $degraded -and -not $recovered -and $items.Count -eq 0) {
        return [pscustomobject]@{
            Level          = 'ok'
            Severity       = 'none'
            Color          = ''
            Fingerprint    = ''
            AlertCount     = 0
            DegradedReason = ''
            Recovered      = $false
            ReadError      = ''
            Attention      = @()
        }
    }
    if ($parts.Count -eq 0) { $parts.Add('attention|' + $overall) }
    return [pscustomobject]@{
        Level          = 'attention'
        Severity       = $(if ($severe) { 'error' } else { 'warning' })
        Color          = $(if ($severe) { 'red' } else { 'amber' })
        Fingerprint    = ($parts -join ';')
        AlertCount     = $count
        DegradedReason = $degraded
        Recovered      = $recovered
        ReadError      = ''
        Attention      = @($items.ToArray())
    }
}
