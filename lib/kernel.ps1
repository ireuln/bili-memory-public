#requires -version 5.1
<#
  Bili Memory durable scheduler kernel.

  The tray is only a host. Scheduling facts live in kernel-state.json:
    - one recurring job per collection/backup mode
    - due -> pending -> starting -> running -> succeeded/failed/pending(retry)
    - a process identity (pid + start ticks) and a per-run token
    - lane serialization: collector lane one at a time, disk lane one at a time

  run-task.ps1 still owns browser/CDP execution, its internal retries and the
  actual file locks. This module only guarantees that scheduled intent is not
  lost, duplicate launches are suppressed and busy workers are deferred.

  All timestamps are stored as ISO-8601 strings with local offset.
  Keep this file ASCII-only for Windows PowerShell 5.1.
#>

. (Join-Path $PSScriptRoot 'atomic-file.ps1')
. (Join-Path $PSScriptRoot 'paths.ps1')

function Get-BiliKernelJobDefinitions {
    return @(
        [pscustomobject]@{ Key = 'History';    Mode = 'history';  Weekly = $false; Lane = 'run';  Order = 1 },
        [pscustomobject]@{ Key = 'Dynamic';    Mode = 'dynamic';  Weekly = $false; Lane = 'run';  Order = 2 },
        [pscustomobject]@{ Key = 'FavQuick';   Mode = 'favq';     Weekly = $false; Lane = 'run';  Order = 3 },
        [pscustomobject]@{ Key = 'WatchUps';   Mode = 'watchups'; Weekly = $false; Lane = 'run';  Order = 4 },
        [pscustomobject]@{ Key = 'Favorites';  Mode = 'fav';      Weekly = $false; Lane = 'run';  Order = 5 },
        [pscustomobject]@{ Key = 'Follows';    Mode = 'follow';   Weekly = $true;  Lane = 'run';  Order = 6 },
        [pscustomobject]@{ Key = 'Backup';     Mode = 'backup';   Weekly = $true;  Lane = 'disk'; Order = 7 },
        [pscustomobject]@{ Key = 'BackupCold'; Mode = 'cold';     Weekly = $true;  Lane = 'disk'; Order = 8 }
    )
}

function Get-BiliKernelProp {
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

function ConvertTo-BiliKernelIso {
    param([DateTime]$At)
    return ([DateTimeOffset]$At).ToString('yyyy-MM-ddTHH:mm:ss.fffzzz', [System.Globalization.CultureInfo]::InvariantCulture)
}

function ConvertFrom-BiliKernelIso {
    param([string]$Text)
    if (-not $Text) { return $null }
    $parsed = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($Text, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind, [ref]$parsed)) {
        return $parsed
    }
    return $null
}

function New-BiliKernelJob {
    param($Definition, [int]$MaxAttempts = 2, [int]$MaxDeferrals = 12)
    return [pscustomobject][ordered]@{
        id                  = ('auto:' + [string]$Definition.Mode)
        key                 = [string]$Definition.Key
        mode                = [string]$Definition.Mode
        lane                = [string]$Definition.Lane
        order               = [int]$Definition.Order
        weekly              = [bool]$Definition.Weekly
        maxAttempts         = [int]$MaxAttempts
        state               = 'idle'
        scheduledDay        = $null
        scheduledAt         = $null
        scheduledTimeText   = $null
        enqueuedAt          = $null
        nextAttemptAt       = $null
        attempts            = 0
        deferredCount       = 0
        maxDeferrals        = [int]$MaxDeferrals
        runId               = $null
        pid                 = $null
        processStartTicksUtc = $null
        startedAt           = $null
        deadlineAt          = $null
        endedAt             = $null
        exitCode            = $null
        lastError           = $null
        lastSuccessAt       = $null
        lastSuccessDay      = $null
        lastFailureAt       = $null
        lastFailureDay      = $null
        totalRuns           = 0
        totalFailures       = 0
    }
}

function New-BiliKernelState {
    param([int]$MaxAttempts = 2, [int]$MaxDeferrals = 12)
    $jobs = @()
    foreach ($def in @(Get-BiliKernelJobDefinitions)) {
        $jobs += (New-BiliKernelJob -Definition $def -MaxAttempts $MaxAttempts -MaxDeferrals $MaxDeferrals)
    }
    return [pscustomobject][ordered]@{
        schemaVersion = 1
        revision      = 0
        updatedAt     = $null
        createdAt     = $null
        migratedFrom  = $null
        seededFromLogs = $false
        degradedReason = $null
        jobs          = @($jobs)
    }
}

function Get-BiliKernelMaxAttempts {
    param($Config)
    $kernel = Get-BiliKernelProp $Config 'Kernel'
    $raw = Get-BiliKernelProp $kernel 'MaxLaunchAttempts'
    $n = 0
    if ($null -ne $raw -and [int]::TryParse([string]$raw, [ref]$n)) {
        if ($n -ge 1 -and $n -le 5) { return $n }
    }
    return 2
}

function Get-BiliKernelMaxDeferrals {
    param($Config)
    $kernel = Get-BiliKernelProp $Config 'Kernel'
    $raw = Get-BiliKernelProp $kernel 'MaxDeferrals'
    $n = 0
    if ($null -ne $raw -and [int]::TryParse([string]$raw, [ref]$n)) {
        if ($n -ge 1 -and $n -le 100) { return $n }
    }
    return 12
}

function Get-BiliKernelMaxRunMinutes {
    param($Config)
    $kernel = Get-BiliKernelProp $Config 'Kernel'
    $raw = Get-BiliKernelProp $kernel 'MaxRunMinutes'
    $n = 0
    if ($null -ne $raw -and [int]::TryParse([string]$raw, [ref]$n)) {
        if ($n -ge 1 -and $n -le 1440) { return $n }
    }
    # run-task may make three attempts of up to 60 minutes plus waits; 240 is
    # a wrapper watchdog, not the normal per-child timeout.
    return 240
}

function Read-BiliKernelJsonFile {
    param([string]$Path)
    $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
    if (-not $raw.Trim()) { throw ('empty json file: ' + $Path) }
    $obj = $raw | ConvertFrom-Json
    if ($null -eq $obj) { throw ('invalid json file: ' + $Path) }
    return $obj
}

function Read-BiliKernelStateFile {
    param([string]$Path, [switch]$AllowCorruptSignal)
    $backup = $Path + '.bak'
    $primaryError = $null
    if ([System.IO.File]::Exists($Path)) {
        try {
            $state = Read-BiliKernelJsonFile -Path $Path
            if ([int]$state.schemaVersion -ne 1 -or $null -eq $state.PSObject.Properties['jobs']) {
                throw 'unsupported kernel state schema'
            }
            $state.jobs = @($state.jobs)
            return [pscustomobject]@{ State = $state; RecoveredFromBackup = $false; Corrupt = $false; BackupError = $null }
        } catch {
            $primaryError = $_.Exception.Message
        }
    }
    $backupError = $null
    $backupPresent = [System.IO.File]::Exists($backup)
    if ($backupPresent) {
        try {
            $state = Read-BiliKernelJsonFile -Path $backup
            if ([int]$state.schemaVersion -ne 1 -or $null -eq $state.PSObject.Properties['jobs']) {
                throw 'unsupported backup schema'
            }
            $state.jobs = @($state.jobs)
            $reason = if ($primaryError) { $primaryError } else { 'primary missing' }
            return [pscustomobject]@{ State = $state; RecoveredFromBackup = $true; Corrupt = $false; BackupError = $reason }
        } catch {
            $backupError = $_.Exception.Message
        }
    }
    if (-not $primaryError -and -not $backupPresent) { return $null }
    $detail = 'primary invalid: ' + $primaryError
    if (-not $primaryError) { $detail = 'primary missing' }
    if ($backupError) { $detail += '; backup invalid: ' + $backupError } else { $detail += '; backup missing' }
    if ($AllowCorruptSignal) {
        return [pscustomobject]@{ State = $null; RecoveredFromBackup = $false; Corrupt = $true; BackupError = $detail }
    }
    throw ('kernel state invalid: ' + $detail)
}

function Repair-BiliKernelState {
    param($State, [DateTime]$Now)
    $changed = $false
    $topDefaults = @{ revision = 0; degradedReason = $null; updatedAt = $null; createdAt = $null }
    foreach ($name in @($topDefaults.Keys)) {
        if ($null -eq $State.PSObject.Properties[$name]) {
            $State | Add-Member -NotePropertyName $name -NotePropertyValue $topDefaults[$name]
            $changed = $true
        }
    }
    $rev = 0
    if (-not [int]::TryParse([string]$State.revision, [ref]$rev) -or $rev -lt 0) {
        $State.revision = 0
        $changed = $true
    }
    foreach ($name in @('updatedAt', 'createdAt')) {
        $text = [string]$State.$name
        if ($text -and $null -eq (ConvertFrom-BiliKernelIso -Text $text)) {
            $State.$name = $null
            $changed = $true
        }
    }
    if ($null -ne $State.degradedReason -and -not ($State.degradedReason -is [string])) {
        $State.degradedReason = [string]$State.degradedReason
        $changed = $true
    }
    $defs = @{}
    foreach ($def in @(Get-BiliKernelJobDefinitions)) { $defs[[string]$def.Mode] = $def }
    $validStates = @('idle', 'pending', 'starting', 'running', 'succeeded', 'failed', 'blocked')
    $dateFields = @('scheduledAt', 'enqueuedAt', 'nextAttemptAt', 'startedAt', 'deadlineAt', 'endedAt', 'lastSuccessAt', 'lastFailureAt')
    $dayFields = @('scheduledDay', 'lastSuccessDay', 'lastFailureDay')
    $originalJobs = @($State.jobs)
    $normalized = New-Object System.Collections.Generic.List[object]
    $seenModes = @{}
    foreach ($rawJob in $originalJobs) {
        if ($null -eq $rawJob -or $null -eq $rawJob.PSObject.Properties['mode']) { continue }
        $mode = [string]$rawJob.mode
        if (-not $defs.ContainsKey($mode) -or $seenModes.ContainsKey($mode)) { continue }
        $seenModes[$mode] = $true
        $normalized.Add($rawJob)
    }
    foreach ($def in @(Get-BiliKernelJobDefinitions)) {
        if (-not $seenModes.ContainsKey([string]$def.Mode)) {
            $normalized.Add((New-BiliKernelJob -Definition $def))
            $changed = $true
        }
    }
    if ($normalized.Count -ne $originalJobs.Count) { $changed = $true }
    # Canonical order also keeps scheduling deterministic after a repair.
    $orderedJobs = New-Object System.Collections.Generic.List[object]
    foreach ($def in @(Get-BiliKernelJobDefinitions)) {
        $job = $null
        foreach ($candidate in $normalized) {
            if ([string]$candidate.mode -eq [string]$def.Mode) { $job = $candidate; break }
        }
        $template = New-BiliKernelJob -Definition $def
        foreach ($prop in $template.PSObject.Properties) {
            if ($null -eq $job.PSObject.Properties[$prop.Name]) {
                $job | Add-Member -NotePropertyName $prop.Name -NotePropertyValue $prop.Value
                $changed = $true
            }
        }
        foreach ($field in @('id', 'key', 'lane')) {
            if ([string]$job.$field -cne [string]$template.$field) {
                $job.$field = [string]$template.$field
                $changed = $true
            }
        }
        if (-not ($job.weekly -is [bool]) -or [bool]$job.weekly -ne [bool]$def.Weekly) {
            $job.weekly = [bool]$def.Weekly
            $changed = $true
        }
        if ($validStates -notcontains [string]$job.state) {
            $job.state = 'idle'
            $changed = $true
        }
        $intDefaults = @{
            attempts = 0; deferredCount = 0; totalRuns = 0; totalFailures = 0
            maxAttempts = 2; maxDeferrals = 12; order = [int]$def.Order
        }
        foreach ($name in @($intDefaults.Keys)) {
            $n = 0
            $valid = [int]::TryParse([string]$job.$name, [ref]$n) -and $n -ge 0
            if ($valid -and $name -eq 'maxAttempts' -and ($n -lt 1 -or $n -gt 5)) { $valid = $false }
            if ($valid -and $name -eq 'maxDeferrals' -and ($n -lt 1 -or $n -gt 100)) { $valid = $false }
            if ($valid -and $name -eq 'order' -and $n -ne [int]$def.Order) { $valid = $false }
            if (-not $valid) {
                $job.$name = [int]$intDefaults[$name]
                $changed = $true
            }
        }
        foreach ($name in $dateFields) {
            $text = [string]$job.$name
            if ($text -and $null -eq (ConvertFrom-BiliKernelIso -Text $text)) {
                $job.$name = $null
                $changed = $true
            }
        }
        foreach ($name in $dayFields) {
            $text = [string]$job.$name
            if ($text -and ($text -notmatch '^\d{4}-\d{2}-\d{2}$')) {
                $job.$name = $null
                $changed = $true
            }
        }
        if ((Test-BiliKernelActiveState -Job $job) -and (-not [string]$job.runId -or -not [string]$job.startedAt)) {
            $job.state = 'idle'
            $job.pid = $null
            $job.processStartTicksUtc = $null
            $job.deadlineAt = $null
            $job.lastError = 'repaired-incomplete-active-intent'
            $changed = $true
        }
        $orderedJobs.Add($job)
    }
    $State.jobs = @($orderedJobs.ToArray())
    return $changed
}

function Save-BiliKernelState {
    param([string]$Root, $State)
    $State.revision = [int]$State.revision + 1
    $State.updatedAt = (ConvertTo-BiliKernelIso -At (Get-Date))
    $path = Join-Path $Root 'kernel-state.json'
    [void](Write-BiliJsonAtomic -Path $path -Value $State -Depth 16)
    return $path
}

function Enter-BiliKernelLock {
    param([string]$Root, [int]$Retries = 30, [int]$DelayMs = 25)
    $path = Join-Path $Root 'kernel-state.lock'
    for ($try = 0; $try -le $Retries; $try++) {
        try {
            return [System.IO.File]::Open($path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
        } catch {
            $io = $_.Exception
            if ($io.InnerException) { $io = $io.InnerException }
            if (-not ($io -is [System.IO.IOException])) { throw }
            if ($try -lt $Retries) { Start-Sleep -Milliseconds $DelayMs }
        }
    }
    return $null
}

function Add-BiliKernelEvent {
    param([string]$Root, [string]$Type, $Job = $null, [string]$Message = '', [string]$RunId = '', [int]$ExitCode = -2147483648)
    $ev = [ordered]@{
        at   = (ConvertTo-BiliKernelIso -At (Get-Date))
        type = $Type
    }
    if ($Job) {
        $ev.mode = [string]$Job.mode
        if ($RunId) { $ev.runId = $RunId } elseif ($Job.runId) { $ev.runId = [string]$Job.runId }
    } elseif ($RunId) { $ev.runId = $RunId }
    if ($Message) { $ev.message = $Message }
    if ($ExitCode -ne -2147483648) { $ev.exit = $ExitCode }
    try {
        $path = Join-Path $Root 'kernel-events.jsonl'
        $line = ($ev | ConvertTo-Json -Compress -Depth 6)
        [System.IO.File]::AppendAllText($path, ($line + [Environment]::NewLine), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
    return [pscustomobject]$ev
}

function Initialize-BiliKernelState {
    param([string]$Root, [string]$LogDir, [DateTime]$Now = (Get-Date), [int]$MaxAttempts = 2, [int]$MaxDeferrals = 12)
    $state = New-BiliKernelState -MaxAttempts $MaxAttempts -MaxDeferrals $MaxDeferrals
    $today = $Now.ToString('yyyy-MM-dd')
    $legacyPath = Join-Path $Root 'automation-state.json'
    $events = New-Object System.Collections.Generic.List[object]
    $usedLegacy = $false
    if ([System.IO.File]::Exists($legacyPath)) {
        try {
            $legacy = Read-BiliKernelJsonFile -Path $legacyPath
            foreach ($job in @($state.jobs)) {
                $raw = Get-BiliKernelProp $legacy ([string]$job.mode)
                $day = [string]$raw
                if ($day -match '^\d{4}-\d{2}-\d{2}$') {
                    $usedLegacy = $true
                    $job.lastSuccessDay = $day
                    # A legacy row meant "taken for that day", not a verified
                    # success. Preserve the no-duplicate contract on migration.
                    $job.lastSuccessAt = if ($day -eq $today) { ConvertTo-BiliKernelIso -At $Now } else { $null }
                    $job.state = if ($day -eq $today) { 'succeeded' } else { 'idle' }
                    $job.endedAt = if ($day -eq $today) { ConvertTo-BiliKernelIso -At $Now } else { $null }
                    $job.exitCode = if ($day -eq $today) { 0 } else { $null }
                    $job.lastError = if ($day -eq $today) { 'legacy-state-imported' } else { $null }
                }
            }
            if ($usedLegacy) {
                $state.migratedFrom = 'automation-state.json'
                $events.Add((Add-BiliKernelEvent -Root $Root -Type 'state.migrated' -Job $null -Message 'legacy automation-state imported; legacy rows are not verified successes'))
            }
        } catch {
            $events.Add((Add-BiliKernelEvent -Root $Root -Type 'state.migration-warning' -Message $_.Exception.Message))
        }
    }
    if (-not $usedLegacy -and $LogDir -and [System.IO.Directory]::Exists($LogDir)) {
        $stamp = $Now.ToString('yyyyMMdd')
        foreach ($job in @($state.jobs)) {
            $pattern = 'run-' + [string]$job.mode + '-' + $stamp + '-*.log'
            $logs = @(Get-ChildItem -LiteralPath $LogDir -Filter $pattern -File -ErrorAction SilentlyContinue)
            if ($logs.Count -gt 0) {
                $job.lastSuccessDay = $today
                $job.lastSuccessAt = ConvertTo-BiliKernelIso -At $Now
                $job.state = 'succeeded'
                $job.endedAt = ConvertTo-BiliKernelIso -At $Now
                $job.exitCode = 0
                $job.lastError = 'seeded-from-today-log'
                $state.seededFromLogs = $true
            }
        }
    }
    $state.createdAt = ConvertTo-BiliKernelIso -At $Now
    $events.Add((Add-BiliKernelEvent -Root $Root -Type 'state.initialized'))
    return [pscustomobject]@{ State = $state; Events = $events.ToArray() }
}

function Get-BiliKernelJobByMode {
    param($State, [string]$Mode)
    foreach ($job in @($State.jobs)) {
        if ([string]$job.mode -eq $Mode) { return $job }
    }
    return $null
}

function Test-BiliKernelActiveState {
    param($Job)
    return ($null -ne $Job -and ([string]$Job.state -eq 'starting' -or [string]$Job.state -eq 'running'))
}

function Get-BiliKernelDefaultProcessProbe {
    param($Job)
    try {
        $proc = [System.Diagnostics.Process]::GetProcessById([int]$Job.pid)
        $ticks = [string]$proc.StartTime.ToUniversalTime().Ticks
        if ($ticks -eq [string]$Job.processStartTicksUtc) {
            return [pscustomobject]@{ Alive = $true; Reason = ''; StartTicksUtc = $ticks }
        }
        return [pscustomobject]@{ Alive = $false; Reason = 'pid-reused'; StartTicksUtc = $ticks }
    } catch {
        return [pscustomobject]@{ Alive = $false; Reason = 'not-running'; StartTicksUtc = $null }
    }
}

function Find-BiliKernelProcessByRunId {
    param([string]$RunId)
    if (-not $RunId) { return $null }
    try {
        $needle = '-KernelRunId "' + $RunId + '"'
        $live = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
            Where-Object { $_.CommandLine -and $_.CommandLine.IndexOf($needle, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 })
        if ($live.Count -eq 0) { return $null }
        $proc = [System.Diagnostics.Process]::GetProcessById([int]$live[0].ProcessId)
        return [pscustomobject]@{
            Pid = [int]$proc.Id
            StartTicksUtc = [string]$proc.StartTime.ToUniversalTime().Ticks
        }
    } catch {
        return $null
    }
}

function Stop-BiliKernelProcessTree {
    param([int]$ProcessId, [string]$StartTicksUtc = '')
    try {
        $taskkill = Join-Path $env:SystemRoot 'System32\taskkill.exe'
        & $taskkill /PID $ProcessId /T /F 2>&1 | Out-Null
        # Confirm the same process identity is gone; a failed or denied
        # termination must not release the lane and invite a duplicate run.
        for ($try = 0; $try -lt 20; $try++) {
            try {
                $proc = [System.Diagnostics.Process]::GetProcessById($ProcessId)
                $ticks = [string]$proc.StartTime.ToUniversalTime().Ticks
                if ($StartTicksUtc -and $ticks -ne $StartTicksUtc) { return $true }
            } catch {
                return $true
            }
            if ($try -lt 19) { Start-Sleep -Milliseconds 100 }
        }
        return $false
    } catch {
        return $false
    }
}

function Invoke-BiliKernelDefaultLauncher {
    param([string]$Root, [string]$Mode, [string]$RunId, [string]$ResultDir)
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $runner = Get-BiliScriptPath -Name 'run-task.ps1' -Root $Root
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ps
    $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $runner + '" -Mode ' + $Mode + ' -KernelRunId "' + $RunId + '" -KernelResultDir "' + $ResultDir + '"'
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $Root
    $proc = [System.Diagnostics.Process]::Start($psi)
    $ticks = $null
    $identityError = $null
    try {
        $ticks = [string]$proc.StartTime.ToUniversalTime().Ticks
    } catch {
        # Process.Start has already succeeded. Keep the pid so the next tick
        # can recover identity by the unique run-id instead of abandoning it.
        $identityError = $_.Exception.Message
    }
    return [pscustomobject]@{
        Pid = [int]$proc.Id
        StartTicksUtc = $ticks
        IdentityError = $identityError
    }
}

function Clear-BiliKernelActiveFields {
    param($Job)
    $Job.pid = $null
    $Job.processStartTicksUtc = $null
    $Job.deadlineAt = $null
}

function Set-BiliKernelDeferred {
    param($Job, [DateTime]$Now, [string]$Message, [int]$ExitCode = 0, [int]$MaxDeferrals = 12)
    if ([int]$Job.attempts -gt 0) { $Job.attempts = [int]$Job.attempts - 1 }
    $Job.deferredCount = [int]$Job.deferredCount + 1
    $Job.endedAt = ConvertTo-BiliKernelIso -At $Now
    $Job.exitCode = if ($ExitCode -ne 0) { $ExitCode } else { $null }
    $Job.lastError = $Message
    Clear-BiliKernelActiveFields -Job $Job
    if ([int]$Job.deferredCount -ge [Math]::Max(1, $MaxDeferrals)) {
        $Job.state = 'blocked'
        $Job.nextAttemptAt = $null
        $Job.lastFailureAt = ConvertTo-BiliKernelIso -At $Now
        $Job.lastFailureDay = if ($Job.scheduledDay) { [string]$Job.scheduledDay } else { $Now.ToString('yyyy-MM-dd') }
        $Job.totalFailures = [int]$Job.totalFailures + 1
        return 'blocked'
    }
    $exponent = [Math]::Min(4, [Math]::Max(0, [int]$Job.deferredCount - 1))
    $delay = [Math]::Min(1800, 120 * [Math]::Pow(2, $exponent))
    $Job.state = 'pending'
    $Job.nextAttemptAt = ConvertTo-BiliKernelIso -At ($Now.AddSeconds([int]$delay))
    return 'deferred'
}

function Set-BiliKernelLaunchFailure {
    param($Job, [DateTime]$Now, [string]$Message, [int]$ExitCode = -1)
    $Job.endedAt = ConvertTo-BiliKernelIso -At $Now
    $Job.exitCode = $ExitCode
    $Job.lastError = $Message
    $Job.totalRuns = [int]$Job.totalRuns + 1
    $Job.totalFailures = [int]$Job.totalFailures + 1
    Clear-BiliKernelActiveFields -Job $Job
    $max = [Math]::Max(1, [int]$Job.maxAttempts)
    if ([int]$Job.attempts -lt $max) {
        $delay = 60 * [Math]::Pow(2, [Math]::Max(0, [int]$Job.attempts - 1))
        $Job.state = 'pending'
        $Job.nextAttemptAt = ConvertTo-BiliKernelIso -At ($Now.AddSeconds([int]$delay))
        return 'retry-scheduled'
    }
    $Job.state = 'failed'
    $Job.nextAttemptAt = $null
    $Job.lastFailureAt = ConvertTo-BiliKernelIso -At $Now
    $Job.lastFailureDay = if ($Job.scheduledDay) { [string]$Job.scheduledDay } else { $Now.ToString('yyyy-MM-dd') }
    return 'failed'
}

function Complete-BiliKernelSuccess {
    param($Job, [DateTime]$Now, [string]$EndedAt = '')
    $ended = ConvertFrom-BiliKernelIso -Text $EndedAt
    $endedLocal = if ($ended) { $ended.LocalDateTime } else { $Now }
    $Job.state = 'succeeded'
    $Job.exitCode = 0
    $Job.endedAt = ConvertTo-BiliKernelIso -At $endedLocal
    $Job.lastSuccessAt = ConvertTo-BiliKernelIso -At $Now
    $Job.lastSuccessDay = [string]$Job.scheduledDay
    $Job.lastError = $null
    $Job.nextAttemptAt = $null
    $Job.totalRuns = [int]$Job.totalRuns + 1
    Clear-BiliKernelActiveFields -Job $Job
}

function Resolve-BiliKernelWorkerExit {
    param([string]$Root, $Job, [DateTime]$Now, $Events, [string]$Reason = 'not-running')
    $resultPath = Join-Path (Join-Path $Root 'kernel-results') ([string]$Job.runId + '.json')
    $result = $null
    if ([System.IO.File]::Exists($resultPath)) {
        try { $result = Read-BiliKernelJsonFile -Path $resultPath } catch { $result = $null }
    }
    if ($result) {
        if ([string]$result.runId -ne [string]$Job.runId -or [string]$result.mode -ne [string]$Job.mode) {
            $result = $null
        }
    }
        if ($result) {
            $parsedExit = 0
            if (-not [int]::TryParse([string](Get-BiliKernelProp $result 'exit'), [ref]$parsedExit)) {
                $result = $null
            }
        }
        if ($result) {
            $state = [string]$result.state
            $exit = $parsedExit
        if ($state -eq 'ok' -and $exit -eq 0) {
            Complete-BiliKernelSuccess -Job $Job -Now $Now -EndedAt ([string]$result.endedAt)
            $Events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.succeeded' -Job $Job -Message 'worker result: ok' -ExitCode 0))
            return
        }
        if ($state -eq 'deferred') {
            $deferOutcome = Set-BiliKernelDeferred -Job $Job -Now $Now -Message ([string]$result.message) -ExitCode $exit -MaxDeferrals ([Math]::Max(1, [int]$Job.maxDeferrals))
            $Events.Add((Add-BiliKernelEvent -Root $Root -Type ('job.' + $deferOutcome) -Job $Job -Message ([string]$result.message) -ExitCode $exit))
            return
        }
        $outcome = Set-BiliKernelLaunchFailure -Job $Job -Now $Now -Message ([string]$result.message) -ExitCode $exit
        if ($outcome -eq 'failed') {
            $Events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.failed' -Job $Job -Message ([string]$result.message) -ExitCode $exit))
        } else {
            $Events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.retry-scheduled' -Job $Job -Message ([string]$result.message) -ExitCode $exit))
        }
        return
    }
    $outcome = Set-BiliKernelLaunchFailure -Job $Job -Now $Now -Message ('worker lost without result (' + $Reason + ')') -ExitCode -1
    if ($outcome -eq 'failed') {
        $Events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.failed' -Job $Job -Message ('worker lost without result (' + $Reason + ')') -ExitCode -1))
    } else {
        $Events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.recovered-lost' -Job $Job -Message ('worker lost without result (' + $Reason + ')') -ExitCode -1))
    }
}

function Invoke-BiliKernelTick {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)]$Config,
        [string]$LogDir = '',
        [DateTime]$Now = (Get-Date),
        [scriptblock]$Launcher = $null,
        [scriptblock]$ProcessProbe = $null,
        [scriptblock]$RunIdProbe = $null,
        [scriptblock]$Terminator = $null,
        [int]$StartGraceSeconds = 30,
        [int]$LockRetries = 30
    )

    $events = New-Object System.Collections.Generic.List[object]
    $launched = New-Object System.Collections.Generic.List[object]
    $Root = [System.IO.Path]::GetFullPath($Root)
    $lock = Enter-BiliKernelLock -Root $Root -Retries $LockRetries
    if (-not $lock) {
        return [pscustomobject]@{ Busy = $true; Changed = $false; Launched = @(); Events = @(); State = $null }
    }

    try {
        $statePath = Join-Path $Root 'kernel-state.json'
        $changed = $false
        $state = $null
        $maxAttempts = Get-BiliKernelMaxAttempts -Config $Config
        $maxDeferrals = Get-BiliKernelMaxDeferrals -Config $Config
        $maxRunMinutes = Get-BiliKernelMaxRunMinutes -Config $Config
        $read = Read-BiliKernelStateFile -Path $statePath -AllowCorruptSignal
        $rebuiltFromCorruption = $false
        if ($read -and $read.Corrupt) {
            # Keep the damaged bytes as evidence and do not let them rotate
            # over a future .bak. A fresh state is built only after this move.
            $stamp = $Now.ToString('yyyyMMdd-HHmmss')
            foreach ($candidatePath in @($statePath, ($statePath + '.bak'))) {
                if ([System.IO.File]::Exists($candidatePath)) {
                    $quarantine = Join-Path $Root ('kernel-state.corrupt-' + $stamp + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
                    try { [System.IO.File]::Move($candidatePath, $quarantine) }
                    catch { throw ('kernel state corrupt and cannot quarantine ' + $candidatePath + ': ' + $_.Exception.Message) }
                }
            }
            $rebuiltFromCorruption = $true
            $events.Add((Add-BiliKernelEvent -Root $Root -Type 'state.corrupt-quarantined' -Message ([string]$read.BackupError)))
            $read = $null
        }
        if ($read) {
            $state = $read.State
            if ($read.RecoveredFromBackup) {
                if ([System.IO.File]::Exists($statePath)) {
                    $quarantine = Join-Path $Root ('kernel-state.corrupt-' + $Now.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6) + '.json')
                    try { [System.IO.File]::Move($statePath, $quarantine) }
                    catch { throw ('recovered backup but cannot quarantine bad primary: ' + $_.Exception.Message) }
                }
                $changed = $true
                $events.Add((Add-BiliKernelEvent -Root $Root -Type 'state.recovered-from-backup' -Message ([string]$read.BackupError)))
            }
            if (Repair-BiliKernelState -State $state -Now $Now) {
                $changed = $true
                $events.Add((Add-BiliKernelEvent -Root $Root -Type 'state.repaired'))
            }
        } else {
            $init = Initialize-BiliKernelState -Root $Root -LogDir $LogDir -Now $Now -MaxAttempts $maxAttempts -MaxDeferrals $maxDeferrals
            $state = $init.State
            foreach ($ev in @($init.Events)) { $events.Add($ev) }
            if ($rebuiltFromCorruption) {
                $state.degradedReason = 'rebuilt-after-corruption; previous state quarantined'
                $events.Add((Add-BiliKernelEvent -Root $Root -Type 'state.rebuilt-after-corruption' -Message ([string]$state.degradedReason)))
            }
            $changed = $true
            $state.jobs = @($state.jobs)
        }

        $defs = @{}
        foreach ($def in @(Get-BiliKernelJobDefinitions)) {
            $defs[[string]$def.Mode] = $def
            $existing = Get-BiliKernelJobByMode -State $state -Mode ([string]$def.Mode)
            if (-not $existing) {
                $job = New-BiliKernelJob -Definition $def -MaxAttempts $maxAttempts -MaxDeferrals $maxDeferrals
                $state.jobs = @($state.jobs) + @($job)
                $changed = $true
            }
            if ($existing -and [int]$existing.maxAttempts -ne $maxAttempts) {
                $existing.maxAttempts = $maxAttempts
                $changed = $true
            }
            if ($existing -and [int]$existing.maxDeferrals -ne $maxDeferrals) {
                $existing.maxDeferrals = $maxDeferrals
                $changed = $true
            }
            if ($existing -and [int]$existing.order -ne [int]$def.Order) {
                $existing.order = [int]$def.Order
                $changed = $true
            }
        }

        # 1. Reconcile workers left from a previous tick or a previous tray.
        foreach ($job in @($state.jobs)) {
            if (-not (Test-BiliKernelActiveState -Job $job)) { continue }
            $waitingForStart = $false
            $alive = $false
            $probe = $null

            $needsIdentityRecovery = (([string]$job.state -eq 'starting' -and $null -eq $job.pid) -or (-not [string]$job.processStartTicksUtc))
            if ($needsIdentityRecovery) {
                # The persisted intent precedes spawn. A crash after spawn but
                # before the pid save may still leave a real worker: first look
                # for its result, then adopt a process carrying this unique runId.
                $resultPath = Join-Path (Join-Path $Root 'kernel-results') ([string]$job.runId + '.json')
                if ([System.IO.File]::Exists($resultPath)) {
                    $probe = [pscustomobject]@{ Alive = $false; Reason = 'result-ready-before-identity' }
                } else {
                    $found = $null
                    if ($RunIdProbe) {
                        try { $found = & $RunIdProbe $job } catch { $found = $null }
                    } else {
                        $found = Find-BiliKernelProcessByRunId -RunId ([string]$job.runId)
                    }
                    if ($found -and [int]$found.Pid -gt 0) {
                        $job.pid = [int]$found.Pid
                        $ticks = $null
                        if ($found.PSObject.Properties['StartTicksUtc']) { $ticks = [string]$found.StartTicksUtc }
                        if (-not $ticks) {
                            try { $ticks = [string]([System.Diagnostics.Process]::GetProcessById([int]$job.pid)).StartTime.ToUniversalTime().Ticks } catch { $ticks = $null }
                        }
                        $job.processStartTicksUtc = $ticks
                        $job.state = 'running'
                        $startedIso = ConvertFrom-BiliKernelIso -Text ([string]$job.startedAt)
                        $startLocal = if ($startedIso) { $startedIso.LocalDateTime } else { $Now }
                        if (-not $job.deadlineAt) { $job.deadlineAt = ConvertTo-BiliKernelIso -At ($startLocal.AddMinutes($maxRunMinutes)) }
                        $changed = $true
                        $alive = $true
                        $events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.recovered-running' -Job $job -Message ('adopted pid ' + [string]$job.pid)))
                    } else {
                        $startedIso = ConvertFrom-BiliKernelIso -Text ([string]$job.startedAt)
                        if ($startedIso -and (($Now - $startedIso.LocalDateTime).TotalSeconds -lt $StartGraceSeconds)) {
                            $waitingForStart = $true
                        } else {
                            $probe = [pscustomobject]@{ Alive = $false; Reason = 'worker-identity-unavailable-after-grace' }
                        }
                    }
                }
            } else {
                if ($ProcessProbe) {
                    try { $probe = & $ProcessProbe $job } catch { $probe = [pscustomobject]@{ Alive = $false; Reason = 'probe-error' } }
                } else {
                    $probe = Get-BiliKernelDefaultProcessProbe -Job $job
                }
                if ($probe -and [bool]$probe.Alive) { $alive = $true }
            }

            if ($alive) {
                if ([string]$job.state -eq 'starting') { $job.state = 'running'; $changed = $true }
                if (-not $job.deadlineAt) {
                    $startedIso = ConvertFrom-BiliKernelIso -Text ([string]$job.startedAt)
                    $startLocal = if ($startedIso) { $startedIso.LocalDateTime } else { $Now }
                    $job.deadlineAt = ConvertTo-BiliKernelIso -At ($startLocal.AddMinutes($maxRunMinutes))
                    $changed = $true
                }
                $deadline = ConvertFrom-BiliKernelIso -Text ([string]$job.deadlineAt)
                if ($deadline -and $Now -gt $deadline.LocalDateTime) {
                    $terminationRequested = $false
                    if ($Terminator) {
                        try {
                            $termResult = & $Terminator $job
                            $terminationRequested = ($null -eq $termResult -or [bool]$termResult)
                        } catch { $terminationRequested = $false }
                    } else {
                        $terminationRequested = Stop-BiliKernelProcessTree -ProcessId ([int]$job.pid) -StartTicksUtc ([string]$job.processStartTicksUtc)
                    }
                    if (-not $terminationRequested) {
                        # Keep ownership of the lane; a denied or failed kill
                        # must not free the lane for a duplicate worker.
                        $retryMinutes = [Math]::Min(60, [Math]::Max(1, $maxRunMinutes))
                        $job.deadlineAt = ConvertTo-BiliKernelIso -At ($Now.AddMinutes($retryMinutes))
                        $job.lastError = 'watchdog termination unverified; retaining worker ownership'
                        $changed = $true
                        $events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.watchdog-termination-unverified' -Job $job -Message $job.lastError))
                        continue
                    }
                    $watchMessage = 'watchdog timeout after ' + [string]$maxRunMinutes + ' minutes; process tree termination requested'
                    $outcome = Set-BiliKernelLaunchFailure -Job $job -Now $Now -Message $watchMessage -ExitCode 124
                    $events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.watchdog-timeout' -Job $job -Message $watchMessage -ExitCode 124))
                    $events.Add((Add-BiliKernelEvent -Root $Root -Type ('job.' + $outcome) -Job $job -Message $watchMessage -ExitCode 124))
                    $changed = $true
                }
                continue
            }
            if ($waitingForStart) { continue }

            $reason = if ($probe -and $probe.PSObject.Properties['Reason']) { [string]$probe.Reason } else { 'not-running' }
            Resolve-BiliKernelWorkerExit -Root $Root -Job $job -Now $Now -Events $events -Reason $reason
            $changed = $true
        }

        # 2. Materialize due occurrences.
        $automation = Get-BiliKernelProp $Config 'Automation'
        $schedule = Get-BiliKernelProp $Config 'Schedule'
        $today = $Now.ToString('yyyy-MM-dd')
        foreach ($job in @($state.jobs)) {
            $def = $defs[[string]$job.mode]
            if (-not $def) { continue }
            $modeSetting = [string](Get-BiliKernelProp $automation ([string]$job.key))
            if ($modeSetting -ne 'scheduled') { continue }
            $timeText = [string](Get-BiliKernelProp $schedule ([string]$job.key))
            if ($timeText -notmatch '^\s*([01]?\d|2[0-3]):([0-5]\d)\s*$') { continue }
            if ([bool]$def.Weekly -and $Now.DayOfWeek -ne [System.DayOfWeek]::Sunday) { continue }
            $dueAt = $Now.Date.AddHours([int]$Matches[1]).AddMinutes([int]$Matches[2])
            $canonicalTime = ([int]$Matches[1]).ToString('00') + ':' + [string]$Matches[2]
            if ($Now -lt $dueAt) { continue }
            if (Test-BiliKernelActiveState -Job $job) { continue }
            if ([string]$job.state -eq 'pending') { continue }
            if ([string]$job.lastSuccessDay -eq $today) { continue }
            if ([string]$job.lastFailureDay -eq $today) { continue }

            $job.state = 'pending'
            $job.scheduledDay = $today
            $job.scheduledAt = ConvertTo-BiliKernelIso -At $dueAt
            $job.scheduledTimeText = $canonicalTime
            $job.enqueuedAt = ConvertTo-BiliKernelIso -At $Now
            $job.nextAttemptAt = $null
            $job.attempts = 0
            $job.deferredCount = 0
            Clear-BiliKernelActiveFields -Job $job
            $job.lastError = $null
            $changed = $true
            $events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.due' -Job $job -Message ('scheduled ' + $timeText)))
        }

        # 3. Revalidate pending work against the current configuration, then
        # launch at most one eligible job per lane per tick.
        $busyLanes = @{}
        foreach ($job in @($state.jobs)) {
            if (Test-BiliKernelActiveState -Job $job) { $busyLanes[[string]$job.lane] = $true }
        }
        $candidates = New-Object System.Collections.Generic.List[object]
        foreach ($job in @($state.jobs)) {
            if ([string]$job.state -ne 'pending') { continue }
            $def = $defs[[string]$job.mode]
            if (-not $def) { continue }
            $modeSetting = [string](Get-BiliKernelProp $automation ([string]$job.key))
            $timeText = [string](Get-BiliKernelProp $schedule ([string]$job.key))
            $timeOk = ($timeText -match '^\s*([01]?\d|2[0-3]):([0-5]\d)\s*$')
            $scheduleChanged = $false
            if ($timeOk) {
                $canonicalTime = ([int]$Matches[1]).ToString('00') + ':' + [string]$Matches[2]
                if (-not $job.scheduledTimeText) {
                    $job.scheduledTimeText = $canonicalTime
                    $changed = $true
                } elseif ([string]$job.scheduledTimeText -ne $canonicalTime) {
                    $scheduleChanged = $true
                }
            }
            if ($modeSetting -ne 'scheduled' -or -not $timeOk -or $scheduleChanged) {
                $job.state = 'idle'
                $job.nextAttemptAt = $null
                $job.lastError = 'cancelled: configuration changed before launch'
                Clear-BiliKernelActiveFields -Job $job
                $changed = $true
                $events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.cancelled' -Job $job -Message $job.lastError))
                continue
            }
            if (-not $job.scheduledDay) { $job.scheduledDay = $today; $changed = $true }
            if (-not $job.scheduledAt) { $job.scheduledAt = ConvertTo-BiliKernelIso -At $Now; $changed = $true }
            $nextAt = ConvertFrom-BiliKernelIso -Text ([string]$job.nextAttemptAt)
            if ($nextAt -and $nextAt.LocalDateTime -gt $Now) { continue }
            $candidates.Add($job)
        }
        $ordered = @($candidates.ToArray() | Sort-Object `
            @{ Expression = { $d = ConvertFrom-BiliKernelIso -Text ([string]$_.scheduledAt); if ($d) { $d } else { [DateTimeOffset]::MinValue } } }, `
            @{ Expression = { [int]$_.order } })
        foreach ($job in $ordered) {
            if ($busyLanes.ContainsKey([string]$job.lane)) { continue }
            $max = [Math]::Max(1, [int]$job.maxAttempts)
            if ([int]$job.attempts -ge $max) {
                $job.state = 'failed'
                $job.lastFailureAt = ConvertTo-BiliKernelIso -At $Now
                $job.lastFailureDay = if ($job.scheduledDay) { [string]$job.scheduledDay } else { $today }
                $job.lastError = 'launch attempts exhausted'
                Clear-BiliKernelActiveFields -Job $job
                $changed = $true
                $events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.failed' -Job $job -Message 'launch attempts exhausted'))
                continue
            }

            $job.attempts = [int]$job.attempts + 1
            $runId = ([string]$job.mode + '-' + $Now.ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 12))
            $job.runId = $runId
            $job.state = 'starting'
            $job.startedAt = ConvertTo-BiliKernelIso -At $Now
            $job.deadlineAt = ConvertTo-BiliKernelIso -At ($Now.AddMinutes($maxRunMinutes))
            $job.endedAt = $null
            $job.exitCode = $null
            $job.nextAttemptAt = $null
            $job.pid = $null
            $job.processStartTicksUtc = $null
            # Persist intent before spawning. A crash after this point becomes a
            # recoverable 'starting' job, never an untracked child process.
            [void](Save-BiliKernelState -Root $Root -State $state)
            $events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.starting' -Job $job -Message ('attempt ' + [string]$job.attempts)))

            $resultDir = Join-Path $Root 'kernel-results'
            if (-not [System.IO.Directory]::Exists($resultDir)) { [void][System.IO.Directory]::CreateDirectory($resultDir) }
            $staleResult = Join-Path $resultDir ($runId + '.json')
            if ([System.IO.File]::Exists($staleResult)) { try { [System.IO.File]::Delete($staleResult) } catch { } }
            $launchInfo = $null
            $launchError = $null
            try {
                if ($Launcher) {
                    $launchInfo = & $Launcher $Root ([string]$job.mode) $runId $resultDir
                } else {
                    $launchInfo = Invoke-BiliKernelDefaultLauncher -Root $Root -Mode ([string]$job.mode) -RunId $runId -ResultDir $resultDir
                }
                if (-not $launchInfo -or $null -eq $launchInfo.Pid) { throw 'launcher returned no pid' }
            } catch {
                $launchError = $_.Exception.Message
            }

            if ($launchError) {
                $outcome = Set-BiliKernelLaunchFailure -Job $job -Now $Now -Message ('launch failed: ' + $launchError) -ExitCode -1
                $changed = $true
                $events.Add((Add-BiliKernelEvent -Root $Root -Type ('job.' + $outcome) -Job $job -Message ('launch failed: ' + $launchError)))
                [void](Save-BiliKernelState -Root $Root -State $state)
                continue
            }

            $job.state = 'running'
            $job.pid = [int]$launchInfo.Pid
            $job.processStartTicksUtc = if ($launchInfo.PSObject.Properties['StartTicksUtc']) { [string]$launchInfo.StartTicksUtc } else { $null }
            $busyLanes[[string]$job.lane] = $true
            $changed = $true
            # Persist worker identity immediately, before any further work that
            # could throw and leave only the pre-spawn 'starting' intent.
            [void](Save-BiliKernelState -Root $Root -State $state)
            $launched.Add([pscustomobject]@{ mode = [string]$job.mode; lane = [string]$job.lane; runId = $runId; pid = [int]$job.pid; attempt = [int]$job.attempts })
            $events.Add((Add-BiliKernelEvent -Root $Root -Type 'job.launched' -Job $job -Message ('pid ' + [string]$job.pid)))
        }

        if ($changed) {
            [void](Save-BiliKernelState -Root $Root -State $state)
        }
        return [pscustomobject]@{
            Busy = $false
            Changed = $changed
            Launched = @($launched.ToArray())
            Events = @($events.ToArray())
            State = $state
        }
    } finally {
        if ($lock) { $lock.Dispose() }
    }
}

function Get-BiliKernelStatus {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Root)
    $path = Join-Path ([System.IO.Path]::GetFullPath($Root)) 'kernel-state.json'
    $lastError = $null
    for ($attempt = 0; $attempt -lt 5; $attempt++) {
        try {
            $read = Read-BiliKernelStateFile -Path $path
            if (-not $read) { return $null }
            return $read
        } catch {
            # Replace can briefly collide with a concurrent reader. Retry a
            # few times before declaring a valid-on-disk state corrupt.
            $lastError = $_
            if ($attempt -lt 4) { Start-Sleep -Milliseconds 50 }
        }
    }
    throw $lastError
}

function Get-BiliKernelSummary {
    [CmdletBinding()]
    param([Parameter(Mandatory = $true)][string]$Root)
    $status = Get-BiliKernelStatus -Root $Root
    if (-not $status) {
        return [pscustomobject]@{
            overall = 'missing'
            degradedReason = $null
            recoveredFromBackup = $false
            backupWarning = $null
            revision = $null
            updatedAt = $null
            counts = [pscustomobject]@{}
            jobs = @()
            attention = @()
        }
    }
    $state = $status.State
    $jobs = @($state.jobs)
    $counts = [ordered]@{}
    foreach ($name in @('idle', 'pending', 'starting', 'running', 'succeeded', 'failed', 'blocked')) {
        $counts[$name] = @($jobs | Where-Object { [string]$_.state -eq $name }).Count
    }
    $attention = @($jobs | Where-Object {
        $explicitlyCancelled = ([string]$_.state -eq 'idle' -and [string]$_.lastError -match '^cancelled:')
        [string]$_.state -in @('failed', 'blocked') -or
        ([string]$_.state -eq 'pending' -and [int]$_.deferredCount -gt 0) -or
        ([string]$_.lastError -and [string]$_.lastError -notmatch '^legacy-state-imported$' -and [string]$_.state -ne 'succeeded' -and -not $explicitlyCancelled)
    } | ForEach-Object {
        [pscustomobject]@{
            mode = [string]$_.mode
            state = [string]$_.state
            attempts = [int]$_.attempts
            deferredCount = [int]$_.deferredCount
            lastError = $_.lastError
            lastFailureAt = $_.lastFailureAt
            scheduledDay = $_.scheduledDay
        }
    })
    $recovered = [bool](Get-BiliKernelProp $status 'RecoveredFromBackup')
    $overall = if ([string]$state.degradedReason -or $recovered -or $attention.Count -gt 0) { 'attention' } else { 'ok' }
    return [pscustomobject]@{
        overall = $overall
        degradedReason = $state.degradedReason
        recoveredFromBackup = $recovered
        backupWarning = if ($recovered) { [string](Get-BiliKernelProp $status 'BackupError') } else { $null }
        revision = [int]$state.revision
        updatedAt = $state.updatedAt
        counts = [pscustomobject]$counts
        jobs = $jobs
        attention = $attention
    }
}
