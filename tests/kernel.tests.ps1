#requires -version 5.1
<#
  Pester 3.4 compatible tests for the durable scheduler kernel.
  ASCII-only for Windows PowerShell 5.1.
#>

$kernelRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $kernelRoot 'lib\kernel.ps1')

function New-KTTime {
    param([string]$Text)
    return [datetime]::ParseExact($Text, 'yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture)
}

function New-KTRoot {
    $path = Join-Path ([System.IO.Path]::GetTempPath()) ('bili-kernel-test-' + [guid]::NewGuid().ToString('N'))
    [void][System.IO.Directory]::CreateDirectory($path)
    return $path
}

function New-KTConfig {
    param([hashtable]$Automation, [hashtable]$Schedule, [int]$MaxAttempts = 2, [int]$MaxDeferrals = 12, [int]$MaxRunMinutes = 240)
    return @{
        Automation = $Automation
        Schedule = $Schedule
        Kernel = @{ MaxLaunchAttempts = $MaxAttempts; MaxDeferrals = $MaxDeferrals; MaxRunMinutes = $MaxRunMinutes }
    }
}

function Set-KTResult {
    param([string]$Root, $Job, [string]$State = 'ok', [int]$ExitCode = 0, [string]$Message = 'test result')
    $dir = Join-Path $Root 'kernel-results'
    [void][System.IO.Directory]::CreateDirectory($dir)
    $path = Join-Path $dir ([string]$Job.runId + '.json')
    $result = [ordered]@{ runId = [string]$Job.runId; mode = [string]$Job.mode; state = $State; exit = $ExitCode; attempt = [int]$Job.attempts; startedAt = [string]$Job.startedAt; endedAt = (ConvertTo-BiliKernelIso -At (Get-Date)); message = $Message }
    [void](Write-BiliJsonAtomic -Path $path -Value $result)
}

function Get-KTState { param([string]$Root) return (Get-BiliKernelStatus -Root $Root).State }

Describe 'atomic JSON storage' {
    It 'replaces with flushed temp, keeps previous as backup and leaves no temp files' {
        $root = New-KTRoot
        try {
            $path = Join-Path $root 'sample.json'
            Write-BiliJsonAtomic -Path $path -Value ([ordered]@{ value = 1; note = 'first' })
            Write-BiliJsonAtomic -Path $path -Value ([ordered]@{ value = 2; note = 'second' })
            $current = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $backup = [System.IO.File]::ReadAllText($path + '.bak', [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [int]$current.value | Should Be 2
            [string]$current.note | Should Be 'second'
            [int]$backup.value | Should Be 1
            @(Get-ChildItem -LiteralPath $root -Force -Filter '.sample.json.tmp.*').Count | Should Be 0
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'kernel initialization and migration' {
    It 'creates eight idle jobs and persists one clean state file' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{} @{}
            $res = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 03:00:00')
            $res.Busy | Should Be $false
            @($res.State.jobs).Count | Should Be 8
            @($res.State.jobs | Where-Object { $_.state -ne 'idle' }).Count | Should Be 0
            (Test-Path (Join-Path $root 'kernel-state.json')) | Should Be $true
            @($res.Launched).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'imports automation-state.json without repeating a job taken for today' {
        $root = New-KTRoot
        try {
            [void](Write-BiliJsonAtomic -Path (Join-Path $root 'automation-state.json') -Value ([ordered]@{ history = '2026-12-20'; backup = '2026-12-19' }))
            $cfg = New-KTConfig @{ History = 'scheduled'; Backup = 'scheduled' } @{ History = '04:00'; Backup = '04:00' }
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $launch = { param($r,$mode,$run,$dir) $null = $script:KTLaunches.Add($mode); [pscustomobject]@{ Pid = 111; StartTicksUtc = '100' } }
            $res = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:05:00') -Launcher $launch -ProcessProbe { param($j) [pscustomobject]@{Alive=$false;Reason='test'} }
            $history = Get-BiliKernelJobByMode -State $res.State -Mode 'history'
            $backup = Get-BiliKernelJobByMode -State $res.State -Mode 'backup'
            [string]$history.state | Should Be 'succeeded'
            [string]$history.lastError | Should Be 'legacy-state-imported'
            [string]$backup.state | Should Be 'running'
            @($script:KTLaunches).Count | Should Be 1
            [string]$script:KTLaunches[0] | Should Be 'backup'
            [string]$res.State.migratedFrom | Should Be 'automation-state.json'
            @($res.Events | Where-Object { $_.type -eq 'state.migrated' }).Count | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'recovers from a corrupt primary using the .bak copy' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{} @{}
            $null = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 03:00:00')
            $statePath = Join-Path $root 'kernel-state.json'
            # A second mutation via a due job creates .bak; then damage primary.
            $cfgDue = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' }
            $null = Invoke-BiliKernelTick -Root $root -Config $cfgDue -Now (New-KTTime '2026-12-20 04:00:00') -Launcher { param($r,$m,$id,$d) [pscustomobject]@{Pid=7;StartTicksUtc='1'} }
            [System.IO.File]::WriteAllText($statePath, '{ damaged', (New-Object System.Text.UTF8Encoding($false)))
            $res = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:01:00') -ProcessProbe { param($j) [pscustomobject]@{Alive=$true;Reason='test'} }
            @($res.State.jobs).Count | Should Be 8
            @($res.Events | Where-Object { $_.type -eq 'state.recovered-from-backup' }).Count | Should Be 1
            $raw = [System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [int]$raw.schemaVersion | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'schedule semantics' {
    It 'does not run before the configured time and runs after it' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' }
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $launch = { param($r,$mode,$run,$dir) $null = $script:KTLaunches.Add($mode); [pscustomobject]@{ Pid=42; StartTicksUtc='420' } }
            $early = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 03:59:59') -Launcher $launch
            @($early.Launched).Count | Should Be 0
            $due = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            @($due.Launched).Count | Should Be 1
            [string]$due.Launched[0].mode | Should Be 'history'
            $job = Get-BiliKernelJobByMode -State $due.State -Mode 'history'
            [string]$job.state | Should Be 'running'
            [int]$job.pid | Should Be 42
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'keeps weekly jobs off Monday and allows them on Sunday after their time' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ Follows = 'scheduled' } @{ Follows = '05:40' }
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $launch = { param($r,$mode,$run,$dir) $null = $script:KTLaunches.Add($mode); [pscustomobject]@{ Pid=43; StartTicksUtc='430' } }
            $monday = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-21 06:00:00') -Launcher $launch
            @($monday.Launched).Count | Should Be 0
            $sundayEarly = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-27 05:39:00') -Launcher $launch
            @($sundayEarly.Launched).Count | Should Be 0
            $sundayDue = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-27 05:40:00') -Launcher $launch
            @($sundayDue.Launched).Count | Should Be 1
            [string]$sundayDue.Launched[0].mode | Should Be 'follow'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'ignores manual jobs and malformed schedule values' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'manual'; Backup = 'scheduled'; Dynamic = 'scheduled' } @{ History = '04:00'; Backup = '25:99'; Dynamic = 'not-a-time' }
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $res = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 23:00:00') -Launcher { param($r,$mode,$run,$dir) $null=$script:KTLaunches.Add($mode); [pscustomobject]@{Pid=9;StartTicksUtc='9'} }
            @($res.Launched).Count | Should Be 0
            @($script:KTLaunches).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'lanes and worker lifecycle' {
    It 'runs one collector and one disk job concurrently, then admits the queued collector after completion' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled'; FavQuick = 'scheduled'; Backup = 'scheduled' } @{ History = '04:00'; FavQuick = '04:00'; Backup = '04:00' }
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $script:KTNextPid = 500
            $launch = { param($r,$mode,$run,$dir) $script:KTNextPid++; $null=$script:KTLaunches.Add($mode); [pscustomobject]@{Pid=$script:KTNextPid;StartTicksUtc=[string]$script:KTNextPid} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            @($t1.Launched).Count | Should Be 2
            (@($t1.Launched | ForEach-Object { $_.mode }) -join ',') | Should BeExactly 'history,backup'
            $s1 = Get-KTState $root
            [string](Get-BiliKernelJobByMode -State $s1 -Mode 'favq').state | Should Be 'pending'

            # Both are still alive -> no duplicate launches and no queued job admitted.
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:01:00') -Launcher $launch -ProcessProbe { param($j) [pscustomobject]@{Alive=$true;Reason='test'} }
            @($t2.Launched).Count | Should Be 0

            # History finishes; favq can use the run lane while disk backup keeps running.
            $h = Get-BiliKernelJobByMode -State $s1 -Mode 'history'
            Set-KTResult -Root $root -Job $h -State 'ok' -ExitCode 0
            $probe = { param($j) [pscustomobject]@{Alive=([string]$j.mode -eq 'backup');Reason='test'} }
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:02:00') -Launcher $launch -ProcessProbe $probe
            @($t3.Launched).Count | Should Be 1
            [string]$t3.Launched[0].mode | Should Be 'favq'
            $s3 = Get-KTState $root
            [string](Get-BiliKernelJobByMode -State $s3 -Mode 'history').state | Should Be 'succeeded'
            [string](Get-BiliKernelJobByMode -State $s3 -Mode 'backup').state | Should Be 'running'
            [string](Get-BiliKernelJobByMode -State $s3 -Mode 'favq').state | Should Be 'running'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'records success once and never relaunches the same daily occurrence' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' }
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $launch = { param($r,$mode,$run,$dir) $null=$script:KTLaunches.Add($mode); [pscustomobject]@{Pid=321;StartTicksUtc='321'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $job = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            Set-KTResult -Root $root -Job $job -State 'ok' -ExitCode 0
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:01:00') -Launcher $launch -ProcessProbe { param($j) [pscustomobject]@{Alive=$false;Reason='exited'} }
            $done = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$done.state | Should Be 'succeeded'
            [int]$done.exitCode | Should Be 0
            [int]$done.totalRuns | Should Be 1
            [string]$done.lastSuccessDay | Should Be '2026-12-20'
            @($t2.Events | Where-Object { $_.type -eq 'job.succeeded' }).Count | Should Be 1
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:02:00') -Launcher $launch
            @($t3.Launched).Count | Should Be 0
            @($script:KTLaunches).Count | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'retries a failed worker with backoff, becomes terminal after max attempts, and resets next day' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' } -MaxAttempts 2
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $script:KTNextPid = 600
            $launch = { param($r,$mode,$run,$dir) $script:KTNextPid++; $null=$script:KTLaunches.Add($mode); [pscustomobject]@{Pid=$script:KTNextPid;StartTicksUtc=[string]$script:KTNextPid} }
            $dead = { param($j) [pscustomobject]@{Alive=$false;Reason='exited'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $j1 = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            Set-KTResult -Root $root -Job $j1 -State 'fail' -ExitCode 2 -Message 'boom'
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:01:00') -Launcher $launch -ProcessProbe $dead
            $j2 = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$j2.state | Should Be 'pending'
            [int]$j2.attempts | Should Be 1
            [string]$j2.nextAttemptAt | Should Not BeNullOrEmpty
            # Still inside backoff: no launch.
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:01:30') -Launcher $launch
            @($t3.Launched).Count | Should Be 0
            # After 60 seconds the second and final attempt is admitted.
            $t4 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:02:01') -Launcher $launch
            @($t4.Launched).Count | Should Be 1
            $j4 = Get-BiliKernelJobByMode -State $t4.State -Mode 'history'
            [int]$j4.attempts | Should Be 2
            Set-KTResult -Root $root -Job $j4 -State 'fail' -ExitCode 2 -Message 'boom again'
            $t5 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:03:00') -Launcher $launch -ProcessProbe $dead
            $j5 = Get-BiliKernelJobByMode -State $t5.State -Mode 'history'
            [string]$j5.state | Should Be 'failed'
            [int]$j5.totalFailures | Should Be 2
            @($t5.Events | Where-Object { $_.type -eq 'job.failed' }).Count | Should Be 1
            # No more same-day retries.
            $t6 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 05:00:00') -Launcher $launch
            @($t6.Launched).Count | Should Be 0
            # Next day's occurrence resets attempts and launches again.
            $t7 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-21 04:00:00') -Launcher $launch
            @($t7.Launched).Count | Should Be 1
            $j7 = Get-BiliKernelJobByMode -State $t7.State -Mode 'history'
            [string]$j7.state | Should Be 'running'
            [int]$j7.attempts | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'treats exit 9 deferred as busy without consuming an attempt and launches after the defer window' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' } -MaxAttempts 1
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $launch = { param($r,$mode,$run,$dir) $null=$script:KTLaunches.Add($mode); [pscustomobject]@{Pid=77;StartTicksUtc='77'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $j1 = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            Set-KTResult -Root $root -Job $j1 -State 'deferred' -ExitCode 9 -Message 'lock busy'
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:05') -Launcher $launch -ProcessProbe { param($j) [pscustomobject]@{Alive=$false;Reason='exited'} }
            $j2 = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$j2.state | Should Be 'pending'
            [int]$j2.attempts | Should Be 0
            [int]$j2.deferredCount | Should Be 1
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:01:00') -Launcher $launch
            @($t3.Launched).Count | Should Be 0
            $t4 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:02:06') -Launcher $launch
            @($t4.Launched).Count | Should Be 1
            [int](Get-BiliKernelJobByMode -State $t4.State -Mode 'history').attempts | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'keeps launch failure durable and retries it instead of marking the day done' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' } -MaxAttempts 2
            $script:KTAttempt = 0
            $launch = { param($r,$mode,$run,$dir) $script:KTAttempt++; if ($script:KTAttempt -eq 1) { throw 'spawn failed' }; [pscustomobject]@{Pid=88;StartTicksUtc='88'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $j1 = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            [string]$j1.state | Should Be 'pending'
            [int]$j1.attempts | Should Be 1
            [string]$j1.lastError | Should Match 'launch failed'
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:01:01') -Launcher $launch
            @($t2.Launched).Count | Should Be 1
            [string](Get-BiliKernelJobByMode -State $t2.State -Mode 'history').state | Should Be 'running'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'recovers a persisted starting intent with no worker or result' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' } -MaxAttempts 2
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher { param($r,$m,$id,$d) [pscustomobject]@{Pid=12;StartTicksUtc='12'} }
            $s = Get-KTState $root
            $j = Get-BiliKernelJobByMode -State $s -Mode 'history'
            $j.state = 'starting'
            $j.pid = $null
            $j.processStartTicksUtc = $null
            [void](Save-BiliKernelState -Root $root -State $s)
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:01:00') -Launcher { param($r,$m,$id,$d) throw 'should not launch during recovery tick' } -ProcessProbe { param($job) [pscustomobject]@{Alive=$false;Reason='none'} }
            $j2 = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$j2.state | Should Be 'pending'
            [string]$j2.lastError | Should Match 'worker lost without result'
            @($t2.Events | Where-Object { $_.type -eq 'job.recovered-lost' }).Count | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'run-task completion handshake' {
    It 'writes an ok result for an isolated fake backup job' {
        $root = New-KTRoot
        try {
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'scripts\run-task.ps1') -Destination (Join-Path $root 'run-task.ps1')
            [void][System.IO.Directory]::CreateDirectory((Join-Path $root 'lib'))
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\atomic-file.ps1') -Destination (Join-Path $root 'lib\atomic-file.ps1')
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\runlock.ps1') -Destination (Join-Path $root 'lib\runlock.ps1')
            [void](Write-BiliJsonAtomic -Path (Join-Path $root 'config.json') -Value @{ DataRoot = $root; Dirs = @{ Log = 'logs'; Profile = 'profile' } })
            [void](Write-BiliTextAtomic -Path (Join-Path $root 'backup-package.ps1') -Text 'exit 0')
            $rd = Join-Path $root 'kernel-results'
            $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $stdout = & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'run-task.ps1') -Mode backup -KernelRunId 'kt-ok-1' -KernelResultDir $rd 2>&1 | Out-String
            $LASTEXITCODE | Should Be 0
            $result = [System.IO.File]::ReadAllText((Join-Path $rd 'kt-ok-1.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [string]$result.state | Should Be 'ok'
            [int]$result.exit | Should Be 0
            [string]$result.runId | Should Be 'kt-ok-1'
            [string]$result.mode | Should Be 'backup'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'writes a fail result when the worker target exits nonzero' {
        $root = New-KTRoot
        try {
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'scripts\run-task.ps1') -Destination (Join-Path $root 'run-task.ps1')
            [void][System.IO.Directory]::CreateDirectory((Join-Path $root 'lib'))
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\atomic-file.ps1') -Destination (Join-Path $root 'lib\atomic-file.ps1')
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\runlock.ps1') -Destination (Join-Path $root 'lib\runlock.ps1')
            [void](Write-BiliJsonAtomic -Path (Join-Path $root 'config.json') -Value @{ DataRoot = $root; Dirs = @{ Log = 'logs'; Profile = 'profile' } })
            [void](Write-BiliTextAtomic -Path (Join-Path $root 'backup-package.ps1') -Text 'exit 7')
            $rd = Join-Path $root 'kernel-results'
            $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $stdout = & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'run-task.ps1') -Mode backup -Retries 0 -RetryDelaySec 0 -KernelRunId 'kt-fail-1' -KernelResultDir $rd 2>&1 | Out-String
            $LASTEXITCODE | Should Be 7
            $result = [System.IO.File]::ReadAllText((Join-Path $rd 'kt-fail-1.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [string]$result.state | Should Be 'fail'
            [int]$result.exit | Should Be 7
            [int]$result.attempt | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'writes a deferred result with exit 9 when the isolated lock is already held' {
        $root = New-KTRoot
        $held = $null
        try {
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'scripts\run-task.ps1') -Destination (Join-Path $root 'run-task.ps1')
            [void][System.IO.Directory]::CreateDirectory((Join-Path $root 'lib'))
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\atomic-file.ps1') -Destination (Join-Path $root 'lib\atomic-file.ps1')
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\runlock.ps1') -Destination (Join-Path $root 'lib\runlock.ps1')
            [void](Write-BiliJsonAtomic -Path (Join-Path $root 'config.json') -Value @{ DataRoot = $root; Dirs = @{ Log = 'logs'; Profile = 'profile' } })
            [void](Write-BiliTextAtomic -Path (Join-Path $root 'backup-package.ps1') -Text 'exit 0')
            $lockPath = Join-Path $root 'run-backup.lock'
            $held = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $rd = Join-Path $root 'kernel-results'
            $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $stdout = & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'run-task.ps1') -Mode backup -KernelRunId 'kt-busy-1' -KernelResultDir $rd 2>&1 | Out-String
            $LASTEXITCODE | Should Be 9
            $result = [System.IO.File]::ReadAllText((Join-Path $rd 'kt-busy-1.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [string]$result.state | Should Be 'deferred'
            [int]$result.exit | Should Be 9
        } finally {
            if ($held) { $held.Dispose() }
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'still keeps manual run-task invocations free of a kernel result requirement' {
        $text = [System.IO.File]::ReadAllText((Join-Path $kernelRoot 'scripts\run-task.ps1'), [System.Text.Encoding]::UTF8)
        $text | Should Match '\[string\]\$KernelRunId = '''''
        $text | Should Match 'Write-KernelResult -State ''deferred'' -ExitCode 9'
        $text | Should Match 'Write-BiliJsonAtomic -Path \$script:KernelResultFile'
    }

    It 'launches the isolated worker through the default launcher and reconciles its persisted result' {
        $root = New-KTRoot
        try {
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'scripts\run-task.ps1') -Destination (Join-Path $root 'run-task.ps1')
            [void][System.IO.Directory]::CreateDirectory((Join-Path $root 'lib'))
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\atomic-file.ps1') -Destination (Join-Path $root 'lib\atomic-file.ps1')
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\runlock.ps1') -Destination (Join-Path $root 'lib\runlock.ps1')
            [void](Write-BiliJsonAtomic -Path (Join-Path $root 'config.json') -Value @{ DataRoot = $root; Dirs = @{ Log = 'logs'; Profile = 'profile' } })
            [void](Write-BiliTextAtomic -Path (Join-Path $root 'backup-package.ps1') -Text 'exit 0')
            $cfg = New-KTConfig @{ Backup = 'scheduled' } @{ Backup = '04:00' }
            $now = New-KTTime '2026-12-20 04:00:00'
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now $now
            @($t1.Launched).Count | Should Be 1
            $job = Get-BiliKernelJobByMode -State $t1.State -Mode 'backup'
            [string]$job.state | Should Be 'running'
            [int]$job.pid | Should BeGreaterThan 0
            $final = $null
            $deadline = (Get-Date).AddSeconds(20)
            while ((Get-Date) -lt $deadline) {
                Start-Sleep -Milliseconds 250
                $tick = Invoke-BiliKernelTick -Root $root -Config $cfg -Now ($now.AddSeconds(5))
                $candidate = Get-BiliKernelJobByMode -State $tick.State -Mode 'backup'
                if ([string]$candidate.state -in @('succeeded', 'failed', 'pending')) { $final = $candidate; break }
            }
            $final | Should Not BeNullOrEmpty
            [string]$final.state | Should Be 'succeeded'
            [int]$final.exitCode | Should Be 0
            [int]$final.totalRuns | Should Be 1
            [string]$final.lastSuccessDay | Should Be '2026-12-20'
            @(Get-Content -LiteralPath (Join-Path $root 'kernel-events.jsonl') -Encoding UTF8 | Where-Object { $_ -match '"type":"job.succeeded"' }).Count | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'crash recovery and worker watchdogs' {
    It 'adopts a live run-id process when a crash happened before pid persistence' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' }
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $launch = { param($r,$mode,$run,$dir) $null=$script:KTLaunches.Add($mode); [pscustomobject]@{Pid=901;StartTicksUtc='901'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $s = Get-KTState $root
            $j = Get-BiliKernelJobByMode -State $s -Mode 'history'
            $runId = [string]$j.runId
            # Snapshot equivalent to crashing after Save(starting) and spawn,
            # before the post-spawn Save(running) could persist pid/ticks.
            $j.state = 'starting'
            $j.pid = $null
            $j.processStartTicksUtc = $null
            [void](Save-BiliKernelState -Root $root -State $s)
            $script:KTProbes = 0
            $probe = { param($job) $script:KTProbes++; if ([string]$job.runId -eq $runId) { [pscustomobject]@{Pid=901;StartTicksUtc='901'} } }
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:10') -Launcher { param($r,$m,$id,$d) throw 'must adopt, not relaunch' } -RunIdProbe $probe -ProcessProbe { param($job) [pscustomobject]@{Alive=$false;Reason='exited'} }
            [int]$script:KTProbes | Should Be 1
            @($t2.Launched).Count | Should Be 0
            $adopted = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$adopted.state | Should Be 'running'
            [int]$adopted.pid | Should Be 901
            [string]$adopted.runId | Should Be $runId
            @($t2.Events | Where-Object { $_.type -eq 'job.recovered-running' }).Count | Should Be 1
            Set-KTResult -Root $root -Job $adopted -State 'ok' -ExitCode 0
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:20') -ProcessProbe { param($job) [pscustomobject]@{Alive=$false;Reason='exited'} }
            $done = Get-BiliKernelJobByMode -State $t3.State -Mode 'history'
            [string]$done.state | Should Be 'succeeded'
            [int]$done.totalRuns | Should Be 1
            @($script:KTLaunches).Count | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'waits for the start grace before treating an unowned intent as lost' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher { param($r,$m,$id,$d) [pscustomobject]@{Pid=902;StartTicksUtc='902'} }
            $s = Get-KTState $root
            $j = Get-BiliKernelJobByMode -State $s -Mode 'history'
            $j.state = 'starting'
            $j.pid = $null
            $j.processStartTicksUtc = $null
            [void](Save-BiliKernelState -Root $root -State $s)
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:10') -RunIdProbe { param($job) $null } -StartGraceSeconds 30
            $waiting = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$waiting.state | Should Be 'starting'
            @($t2.Events | Where-Object { $_.type -eq 'job.recovered-lost' }).Count | Should Be 0
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:40') -RunIdProbe { param($job) $null } -StartGraceSeconds 30
            $lost = Get-BiliKernelJobByMode -State $t3.State -Mode 'history'
            [string]$lost.state | Should Be 'pending'
            [string]$lost.lastError | Should Match 'worker-identity-unavailable-after-grace'
            @($t3.Launched).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'terminates an overdue process tree and schedules a bounded retry' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' } -MaxRunMinutes 1
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $script:KTNextPid = 909
            $script:KTKilled = New-Object System.Collections.ArrayList
            $launch = { param($r,$mode,$run,$dir) $script:KTNextPid++; $null=$script:KTLaunches.Add([int]$script:KTNextPid); [pscustomobject]@{Pid=$script:KTNextPid;StartTicksUtc=[string]$script:KTNextPid} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:02:00') -Launcher $launch -ProcessProbe { param($job) [pscustomobject]@{Alive=$true;Reason='alive'} } -Terminator { param($job) $null=$script:KTKilled.Add([int]$job.pid) }
            $after = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [int]$script:KTKilled[0] | Should Be 910
            [string]$after.state | Should Be 'pending'
            [int]$after.exitCode | Should Be 124
            [string]$after.lastError | Should Match 'watchdog timeout'
            $after.deadlineAt | Should BeNullOrEmpty
            @($t2.Events | Where-Object { $_.type -eq 'job.watchdog-timeout' }).Count | Should Be 1
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:03:00') -Launcher $launch
            @($script:KTLaunches).Count | Should Be 2
            [int]$t3.Launched[0].pid | Should Be 911
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'validates result runId and mode and ignores malformed exit values' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' }
            $script:KTNextPid = 819
            $launch = { param($r,$mode,$run,$dir) $script:KTNextPid++; [pscustomobject]@{Pid=$script:KTNextPid;StartTicksUtc=[string]$script:KTNextPid} }
            $dead = { param($job) [pscustomobject]@{Alive=$false;Reason='exited'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $job = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            $rd = Join-Path $root 'kernel-results'
            $wrong = [ordered]@{ runId=[string]$job.runId; mode='backup'; state='ok'; exit=0; endedAt=(ConvertTo-BiliKernelIso -At (Get-Date)) }
            [void](Write-BiliJsonAtomic -Path (Join-Path $rd ([string]$job.runId + '.json')) -Value $wrong)
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:01:00') -Launcher $launch -ProcessProbe $dead
            $rejected = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$rejected.state | Should Be 'pending'
            [string]$rejected.lastError | Should Match 'worker lost without result'
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:02:00') -Launcher $launch -ProcessProbe $dead
            @($t3.Launched).Count | Should Be 1
            $job2 = Get-BiliKernelJobByMode -State $t3.State -Mode 'history'
            $badExit = [ordered]@{ runId=[string]$job2.runId; mode='history'; state='ok'; exit='not-an-int'; endedAt=(ConvertTo-BiliKernelIso -At (Get-Date)) }
            [void](Write-BiliJsonAtomic -Path (Join-Path $rd ([string]$job2.runId + '.json')) -Value $badExit)
            $t4 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:03:00') -ProcessProbe $dead
            $failed = Get-BiliKernelJobByMode -State $t4.State -Mode 'history'
            [string]$failed.state | Should Be 'failed'
            [int]$failed.totalRuns | Should Be 2
            [int]$failed.totalFailures | Should Be 2
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'durable deferral and configuration changes' {
    It 'turns repeated deferrals into a visible blocked terminal state' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' } -MaxDeferrals 3
            $script:KTNextPid = 700
            $launch = { param($r,$mode,$run,$dir) $script:KTNextPid++; [pscustomobject]@{Pid=$script:KTNextPid;StartTicksUtc=[string]$script:KTNextPid} }
            $dead = { param($job) [pscustomobject]@{Alive=$false;Reason='exited'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $j1 = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            Set-KTResult -Root $root -Job $j1 -State 'deferred' -ExitCode 8
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:02:00') -Launcher $launch -ProcessProbe $dead
            @($t2.Launched).Count | Should Be 0
            $d1 = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [int]$d1.deferredCount | Should Be 1
            [string]$d1.state | Should Be 'pending'
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:06:00') -Launcher $launch -ProcessProbe $dead
            @($t3.Launched).Count | Should Be 1
            $j2 = Get-BiliKernelJobByMode -State $t3.State -Mode 'history'
            Set-KTResult -Root $root -Job $j2 -State 'deferred' -ExitCode 8
            $t4 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:10:00') -Launcher $launch -ProcessProbe $dead
            @($t4.Launched).Count | Should Be 0
            $d2 = Get-BiliKernelJobByMode -State $t4.State -Mode 'history'
            [int]$d2.deferredCount | Should Be 2
            $t5 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:18:00') -Launcher $launch -ProcessProbe $dead
            @($t5.Launched).Count | Should Be 1
            $j3 = Get-BiliKernelJobByMode -State $t5.State -Mode 'history'
            Set-KTResult -Root $root -Job $j3 -State 'deferred' -ExitCode 8
            $t6 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:19:00') -Launcher $launch -ProcessProbe $dead
            $blocked = Get-BiliKernelJobByMode -State $t6.State -Mode 'history'
            [string]$blocked.state | Should Be 'blocked'
            [int]$blocked.deferredCount | Should Be 3
            [int]$blocked.attempts | Should Be 0
            [string]$blocked.lastFailureDay | Should Be '2026-12-20'
            $blocked.nextAttemptAt | Should BeNullOrEmpty
            @($t6.Events | Where-Object { $_.type -eq 'job.blocked' }).Count | Should Be 1
            @($t6.Launched).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'cancels pending work if automation or its time changes before launch' {
        $root = New-KTRoot
        try {
            $cfg1 = New-KTConfig @{ History = 'scheduled'; FavQuick = 'scheduled'; Dynamic = 'scheduled' } @{ History = '04:00'; FavQuick = '04:00'; Dynamic = '04:00' }
            $launch = { param($r,$mode,$run,$dir) [pscustomobject]@{Pid=555;StartTicksUtc='555'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg1 -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            [string](Get-BiliKernelJobByMode -State $t1.State -Mode 'favq').state | Should Be 'pending'
            $cfg2 = New-KTConfig @{ History = 'scheduled'; FavQuick = 'manual'; Dynamic = 'scheduled' } @{ History = '04:00'; FavQuick = '04:00'; Dynamic = '04:10' }
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg2 -Now (New-KTTime '2026-12-20 04:01:00') -Launcher $launch -ProcessProbe { param($job) [pscustomobject]@{Alive=$true;Reason='alive'} }
            @($t2.Launched).Count | Should Be 0
            $fav = Get-BiliKernelJobByMode -State $t2.State -Mode 'favq'
            $dyn = Get-BiliKernelJobByMode -State $t2.State -Mode 'dynamic'
            [string]$fav.state | Should Be 'idle'
            [string]$dyn.state | Should Be 'idle'
            [string]$fav.lastError | Should Match 'configuration changed before launch'
            [string]$dyn.lastError | Should Match 'configuration changed before launch'
            @($t2.Events | Where-Object { $_.type -eq 'job.cancelled' }).Count | Should Be 2
            $summary = Get-BiliKernelSummary -Root $root
            [string]$summary.overall | Should Be 'ok'
            @($summary.attention).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'uses the scheduled occurrence day when success is reconciled after midnight' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '23:58' }
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $launch = { param($r,$mode,$run,$dir) $null=$script:KTLaunches.Add($mode); [pscustomobject]@{Pid=933;StartTicksUtc='933'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 23:58:00') -Launcher $launch
            $j = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            Set-KTResult -Root $root -Job $j -State 'ok' -ExitCode 0
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-21 00:05:00') -Launcher $launch -ProcessProbe { param($job) [pscustomobject]@{Alive=$false;Reason='exited'} }
            $done = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$done.state | Should Be 'succeeded'
            [string]$done.lastSuccessDay | Should Be '2026-12-20'
            @($script:KTLaunches).Count | Should Be 1
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-21 23:58:00') -Launcher $launch
            @($t3.Launched).Count | Should Be 1
            @($script:KTLaunches).Count | Should Be 2
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'does not let a prior-day terminal failure suppress the next occurrence' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '23:58' } -MaxAttempts 1
            $script:KTLaunches = New-Object System.Collections.ArrayList
            $launch = { param($r,$mode,$run,$dir) $null=$script:KTLaunches.Add($mode); [pscustomobject]@{Pid=944;StartTicksUtc='944'} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 23:58:00') -Launcher $launch
            $j = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            Set-KTResult -Root $root -Job $j -State 'fail' -ExitCode 7
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-21 00:05:00') -Launcher $launch -ProcessProbe { param($job) [pscustomobject]@{Alive=$false;Reason='exited'} }
            $failed = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$failed.state | Should Be 'failed'
            [string]$failed.lastFailureDay | Should Be '2026-12-20'
            $t3 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-21 23:58:00') -Launcher $launch
            @($t3.Launched).Count | Should Be 1
            @($script:KTLaunches).Count | Should Be 2
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'state repair and operator diagnostics' {
    It 'quarantines both bad files and rebuilds with a durable degraded reason' {
        $root = New-KTRoot
        try {
            $path = Join-Path $root 'kernel-state.json'
            $valid = New-BiliKernelState
            [void](Write-BiliJsonAtomic -Path $path -Value $valid)
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($path + '.bak', '{ bad backup', $utf8)
            [System.IO.File]::WriteAllText($path, '{ bad primary', $utf8)
            $cfg = New-KTConfig @{} @{}
            $t = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 03:00:00')
            [string]$t.State.degradedReason | Should Match 'rebuilt-after-corruption'
            @($t.State.jobs).Count | Should Be 8
            @(Get-ChildItem -LiteralPath $root -Filter 'kernel-state.corrupt-*.json' -File).Count | Should Be 2
            @($t.Events | Where-Object { $_.type -eq 'state.corrupt-quarantined' }).Count | Should Be 1
            @($t.Events | Where-Object { $_.type -eq 'state.rebuilt-after-corruption' }).Count | Should Be 1
            $summary = Get-BiliKernelSummary -Root $root
            [string]$summary.overall | Should Be 'attention'
            [string]$summary.degradedReason | Should Match 'quarantined'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'keeps the valid backup intact when quarantining a corrupt primary' {
        $root = New-KTRoot
        try {
            $cfg0 = New-KTConfig @{} @{}
            $null = Invoke-BiliKernelTick -Root $root -Config $cfg0 -Now (New-KTTime '2026-12-20 03:00:00')
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' }
            $null = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher { param($r,$m,$id,$d) [pscustomobject]@{Pid=771;StartTicksUtc='771'} }
            $path = Join-Path $root 'kernel-state.json'
            [System.IO.File]::WriteAllText($path, '{ broken primary', (New-Object System.Text.UTF8Encoding($false)))
            $beforeTick = Get-BiliKernelSummary -Root $root
            [string]$beforeTick.overall | Should Be 'attention'
            $beforeTick.recoveredFromBackup | Should Be $true
            $t = Invoke-BiliKernelTick -Root $root -Config $cfg0 -Now (New-KTTime '2026-12-20 04:01:00') -ProcessProbe { param($job) [pscustomobject]@{Alive=$true;Reason='alive'} }
            @($t.Events | Where-Object { $_.type -eq 'state.recovered-from-backup' }).Count | Should Be 1
            @(Get-ChildItem -LiteralPath $root -Filter 'kernel-state.corrupt-*.json' -File).Count | Should Be 1
            $backupState = [System.IO.File]::ReadAllText($path + '.bak', [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            @($backupState.jobs).Count | Should Be 8
            [int]$backupState.schemaVersion | Should Be 1
            $primaryState = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            @($primaryState.jobs).Count | Should Be 8
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'repairs malformed job fields, duplicates and missing jobs in a valid JSON state' {
        $root = New-KTRoot
        try {
            $s = New-BiliKernelState
            $hist = $s.jobs[0]
            $hist.nextAttemptAt = 'not-a-date'
            $hist.lastFailureDay = 'garbage'
            $hist.lane = 'wrong-lane'
            $hist.maxAttempts = '999'
            $hist.attempts = 'oops'
            $dyn = $s.jobs[1]
            $dyn.state = 'running'
            $dyn.runId = $null
            $dyn.startedAt = $null
            $dyn.pid = 123
            $dyn.deadlineAt = 'not-a-date'
            $fav = $s.jobs[2]
            $dup = $fav | ConvertTo-Json -Depth 8 | ConvertFrom-Json
            $s.revision = 'oops'
            $s.jobs = @($hist, $dyn, $fav, $dup)
            [void](Write-BiliJsonAtomic -Path (Join-Path $root 'kernel-state.json') -Value $s)
            $t = Invoke-BiliKernelTick -Root $root -Config (New-KTConfig @{} @{}) -Now (New-KTTime '2026-12-20 03:00:00')
            @($t.State.jobs).Count | Should Be 8
            @($t.State.jobs | ForEach-Object { [string]$_.mode } | Select-Object -Unique).Count | Should Be 8
            (@($t.State.jobs | ForEach-Object { [int]$_.order }) -join ',') | Should Be '1,2,3,4,5,6,7,8'
            $h = Get-BiliKernelJobByMode -State $t.State -Mode 'history'
            [string]$h.lane | Should Be 'run'
            [int]$h.maxAttempts | Should Be 2
            [int]$h.attempts | Should Be 0
            $h.nextAttemptAt | Should BeNullOrEmpty
            $h.lastFailureDay | Should BeNullOrEmpty
            $d = Get-BiliKernelJobByMode -State $t.State -Mode 'dynamic'
            [string]$d.state | Should Be 'idle'
            [string]$d.lastError | Should Be 'repaired-incomplete-active-intent'
            $d.pid | Should BeNullOrEmpty
            $d.deadlineAt | Should BeNullOrEmpty
            @($t.Events | Where-Object { $_.type -eq 'state.repaired' }).Count | Should Be 1
            $raw = [System.IO.File]::ReadAllText((Join-Path $root 'kernel-state.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [int]$raw.revision | Should BeGreaterThan 0
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'exposes blocked or failed work through the read-only summary and CLI JSON' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' } -MaxDeferrals 1
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher { param($r,$m,$id,$d) [pscustomobject]@{Pid=801;StartTicksUtc='801'} }
            $j = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            Set-KTResult -Root $root -Job $j -State 'deferred' -ExitCode 8
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:02:00') -ProcessProbe { param($job) [pscustomobject]@{Alive=$false;Reason='exited'} }
            [string](Get-BiliKernelJobByMode -State $t2.State -Mode 'history').state | Should Be 'blocked'
            $summary = Get-BiliKernelSummary -Root $root
            [string]$summary.overall | Should Be 'attention'
            [int]$summary.counts.blocked | Should Be 1
            @($summary.attention).Count | Should Be 1
            [string]$summary.attention[0].mode | Should Be 'history'
            $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $raw = & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $kernelRoot 'tools\kernel-status.ps1') -Root $root -Json 2>&1 | Out-String
            $LASTEXITCODE | Should Be 0
            $cli = $raw | ConvertFrom-Json
            [string]$cli.overall | Should Be 'attention'
            [int]$cli.counts.blocked | Should Be 1
            @($cli.attention).Count | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}

Describe 'final hardening edges' {
    It 'retains worker ownership when watchdog termination is not confirmed' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' } -MaxRunMinutes 1
            $launch = { param($r,$m,$id,$d) [pscustomobject]@{Pid=950;StartTicksUtc='950'} }
            $null = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:02:00') -Launcher { param($r,$m,$id,$d) throw 'must not relaunch' } -ProcessProbe { param($job) [pscustomobject]@{Alive=$true;Reason='alive'} } -Terminator { param($job) $false }
            $held = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$held.state | Should Be 'running'
            [int]$held.pid | Should Be 950
            [string]$held.lastError | Should Match 'termination unverified'
            $held.deadlineAt | Should Not BeNullOrEmpty
            @($t2.Events | Where-Object { $_.type -eq 'job.watchdog-termination-unverified' }).Count | Should Be 1
            @($t2.Events | Where-Object { $_.type -eq 'job.watchdog-timeout' }).Count | Should Be 0
            @($t2.Launched).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'keeps a spawned worker running when identity ticks were not returned, then adopts it' {
        $root = New-KTRoot
        try {
            $cfg = New-KTConfig @{ History = 'scheduled' } @{ History = '04:00' }
            $launch = { param($r,$m,$id,$d) [pscustomobject]@{Pid=961} }
            $t1 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:00') -Launcher $launch
            $first = Get-BiliKernelJobByMode -State $t1.State -Mode 'history'
            [string]$first.state | Should Be 'running'
            [int]$first.pid | Should Be 961
            $first.processStartTicksUtc | Should BeNullOrEmpty
            $t2 = Invoke-BiliKernelTick -Root $root -Config $cfg -Now (New-KTTime '2026-12-20 04:00:10') -Launcher { param($r,$m,$id,$d) throw 'must not relaunch' } -RunIdProbe { param($job) [pscustomobject]@{Pid=961;StartTicksUtc='961'} } -ProcessProbe { param($job) [pscustomobject]@{Alive=$false;Reason='exited'} }
            @($t2.Launched).Count | Should Be 0
            $adopted = Get-BiliKernelJobByMode -State $t2.State -Mode 'history'
            [string]$adopted.state | Should Be 'running'
            [string]$adopted.processStartTicksUtc | Should Be '961'
            @($t2.Events | Where-Object { $_.type -eq 'job.recovered-running' }).Count | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'quarantines an invalid backup even when the primary is missing' {
        $root = New-KTRoot
        try {
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText((Join-Path $root 'kernel-state.json.bak'), '{ bad orphan backup', $utf8)
            $t = Invoke-BiliKernelTick -Root $root -Config (New-KTConfig @{} @{}) -Now (New-KTTime '2026-12-20 03:00:00')
            [string]$t.State.degradedReason | Should Match 'rebuilt-after-corruption'
            @(Get-ChildItem -LiteralPath $root -Filter 'kernel-state.corrupt-*.json' -File).Count | Should Be 1
            (Test-Path (Join-Path $root 'kernel-state.json')) | Should Be $true
            @($t.Events | Where-Object { $_.type -eq 'state.corrupt-quarantined' }).Count | Should Be 1
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'finds and terminates a real PowerShell process by run id in the default path' {
        $root = New-KTRoot
        $proc = $null
        try {
            [void](Write-BiliTextAtomic -Path (Join-Path $root 'wait.ps1') -Text "param([string]`$KernelRunId)`r`nStart-Sleep -Seconds 30`r`n")
            $token = 'kt-real-adopt-' + [guid]::NewGuid().ToString('N').Substring(0, 10)
            $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $ps
            $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $root 'wait.ps1') + '" -KernelRunId "' + $token + '"'
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $proc = [System.Diagnostics.Process]::Start($psi)
            $found = $null
            for ($i = 0; $i -lt 30; $i++) {
                $found = Find-BiliKernelProcessByRunId -RunId $token
                if ($found) { break }
                Start-Sleep -Milliseconds 100
            }
            $found | Should Not BeNullOrEmpty
            [int]$found.Pid | Should Be $proc.Id
            [string]$found.StartTicksUtc | Should Be ([string]$proc.StartTime.ToUniversalTime().Ticks)
            $stopped = Stop-BiliKernelProcessTree -ProcessId ([int]$found.Pid) -StartTicksUtc ([string]$found.StartTicksUtc)
            $stopped | Should Be $true
            $proc.WaitForExit(3000) | Should Be $true
            (Find-BiliKernelProcessByRunId -RunId $token) | Should BeNullOrEmpty
        } finally {
            if ($proc) {
                try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
                try { [void]$proc.WaitForExit(2000) } catch { }
            }
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'marks status fail rather than green when kernel result acknowledgement fails' {
        $root = New-KTRoot
        try {
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'scripts\run-task.ps1') -Destination (Join-Path $root 'run-task.ps1')
            [void][System.IO.Directory]::CreateDirectory((Join-Path $root 'lib'))
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\atomic-file.ps1') -Destination (Join-Path $root 'lib\atomic-file.ps1')
            Copy-Item -LiteralPath (Join-Path $kernelRoot 'lib\runlock.ps1') -Destination (Join-Path $root 'lib\runlock.ps1')
            [void](Write-BiliJsonAtomic -Path (Join-Path $root 'config.json') -Value @{ DataRoot = $root; Dirs = @{ Log = 'logs'; Profile = 'profile' } })
            [void](Write-BiliTextAtomic -Path (Join-Path $root 'backup-package.ps1') -Text 'exit 0')
            $rd = Join-Path $root 'kernel-results'
            [void][System.IO.Directory]::CreateDirectory((Join-Path $rd 'kt-ackfail.json'))
            $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
            $stdout = & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'run-task.ps1') -Mode backup -KernelRunId 'kt-ackfail' -KernelResultDir $rd 2>&1 | Out-String
            $LASTEXITCODE | Should Be 1
            $status = [System.IO.File]::ReadAllText((Join-Path $root 'status-backup.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [string]$status.state | Should Be 'fail'
            [string]$status.message | Should Match 'kernel result not acknowledged'
        } finally { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
