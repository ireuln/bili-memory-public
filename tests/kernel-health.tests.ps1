#requires -version 5.1
# Pure host-facing health projection tests. ASCII-only for PS 5.1.

$healthRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $healthRoot 'lib\kernel-health.ps1')

Describe 'kernel health projection' {
    It 'treats missing, empty and healthy summaries as no alert' {
        $missing = Get-BiliKernelHealthView -Summary ([pscustomobject]@{ overall = 'missing' })
        [string]$missing.Level | Should Be 'missing'
        [int]$missing.AlertCount | Should Be 0
        $ok = Get-BiliKernelHealthView -Summary ([pscustomobject]@{ overall = 'ok'; attention = @(); degradedReason = $null; recoveredFromBackup = $false })
        [string]$ok.Level | Should Be 'ok'
        [string]$ok.Color | Should Be ''
        [string]$ok.Fingerprint | Should Be ''
    }

    It 'marks failed and blocked work severe, stable and changes fingerprint on new evidence' {
        $failed = [pscustomobject]@{ mode = 'history'; state = 'failed'; lastError = 'boom'; lastFailureAt = '2026-12-20T04:00:00+08:00'; deferredCount = 0 }
        $blocked = [pscustomobject]@{ mode = 'favq'; state = 'blocked'; lastError = 'still busy'; lastFailureAt = '2026-12-20T04:10:00+08:00'; deferredCount = 12 }
        $summary = [pscustomobject]@{ overall = 'attention'; attention = @($failed, $blocked); degradedReason = $null; recoveredFromBackup = $false }
        $a = Get-BiliKernelHealthView -Summary $summary
        $b = Get-BiliKernelHealthView -Summary $summary
        [string]$a.Level | Should Be 'attention'
        [string]$a.Severity | Should Be 'error'
        [string]$a.Color | Should Be 'red'
        [int]$a.AlertCount | Should Be 2
        [string]$a.Attention[0].Mode | Should Be 'history'
        [string]$a.Attention[1].State | Should Be 'blocked'
        [string]$a.Fingerprint | Should BeExactly ([string]$b.Fingerprint)
        $changed = [pscustomobject]@{ mode = 'history'; state = 'failed'; lastError = 'boom again'; lastFailureAt = '2026-12-20T05:00:00+08:00'; deferredCount = 0 }
        $c = Get-BiliKernelHealthView -Summary ([pscustomobject]@{ overall = 'attention'; attention = @($changed, $blocked); degradedReason = $null; recoveredFromBackup = $false })
        [string]$c.Fingerprint | Should Not Be ([string]$a.Fingerprint)
    }

    It 'keeps deferred retry pending in warning colour rather than alarming red' {
        $pending = [pscustomobject]@{ mode = 'backup'; state = 'pending'; lastError = 'another run holds the lock'; lastFailureAt = $null; deferredCount = 2 }
        $view = Get-BiliKernelHealthView -Summary ([pscustomobject]@{ overall = 'attention'; attention = @($pending); degradedReason = $null; recoveredFromBackup = $false })
        [string]$view.Level | Should Be 'attention'
        [string]$view.Severity | Should Be 'warning'
        [string]$view.Color | Should Be 'amber'
        [int]$view.AlertCount | Should Be 1
    }

    It 'makes a rebuilt degraded state red even before any job failure is present' {
        $view = Get-BiliKernelHealthView -Summary ([pscustomobject]@{ overall = 'attention'; attention = @(); degradedReason = 'rebuilt-after-corruption'; recoveredFromBackup = $false })
        [string]$view.Severity | Should Be 'error'
        [string]$view.Color | Should Be 'red'
        [int]$view.AlertCount | Should Be 1
        [string]$view.DegradedReason | Should Be 'rebuilt-after-corruption'
        [string]$view.Fingerprint | Should Match '^degraded='
    }

    It 'reports backup recovery as a non-severe attention until the next tick heals primary' {
        $view = Get-BiliKernelHealthView -Summary ([pscustomobject]@{ overall = 'attention'; attention = @(); degradedReason = $null; recoveredFromBackup = $true; backupWarning = 'primary missing' })
        [string]$view.Severity | Should Be 'warning'
        [string]$view.Color | Should Be 'amber'
        $view.Recovered | Should Be $true
        [string]$view.Fingerprint | Should Match '^recovered=primary missing'
    }

    It 'surfaces an unreadable kernel state as red with a stable error fingerprint' {
        $a = Get-BiliKernelHealthView -ReadError 'access denied'
        $b = Get-BiliKernelHealthView -ReadError 'access denied'
        [string]$a.Level | Should Be 'attention'
        [string]$a.Severity | Should Be 'error'
        [string]$a.Color | Should Be 'red'
        [int]$a.AlertCount | Should Be 1
        [string]$a.Fingerprint | Should BeExactly ([string]$b.Fingerprint)
    }
}
