#requires -version 5.1
<#
  Robust wrapper around collect.ps1 / backup-package.ps1 for scheduled use.

  Adds what a bare scheduled task lacks:
    - single-instance lock   (two runs can never overlap and fight over the profile)
    - hard timeout           (kills the whole process tree, not just the parent)
    - bounded retry          (transient network/CDP failures retry, real ones don't loop forever)
    - status.json            (machine-readable state for the tray indicator)
    - per-run log file       (stdout/stderr captured, nothing lost)

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\run-task.ps1 -Mode history
    ... -Mode fav -TimeoutMinutes 90
    ... -Mode backup
    ... -Mode cold        (text-only cold copy, see backup-cold.ps1)
#>
[CmdletBinding()]
param(
    [ValidateSet('history', 'fav', 'favq', 'backup', 'follow', 'cold', 'dynamic', 'watchups')]
    [string]$Mode = 'history',
    [int]$TimeoutMinutes = 60,
    [int]$Retries = 2,
    [int]$RetryDelaySec = 120,
    [int]$NetWaitSec = 300,
    [switch]$Yes,
    [string]$KernelRunId = '',
    [string]$KernelResultDir = ''
)

$ErrorActionPreference = 'Stop'
# --- encoding bootstrap -------------------------------------------------------
# A child PowerShell writes its output as UTF-8 while the parent decodes with
# the ANSI code page, which is how "access denied" turns into mojibake in an
# error dialog. Both sides agreeing on UTF-8 avoids that. A hidden process has
# no console, hence the catch.
try {
    $script:OutEncoding = New-Object System.Text.UTF8Encoding($false)
    [Console]::OutputEncoding = $script:OutEncoding
    $OutputEncoding = $script:OutEncoding
} catch { }
# -----------------------------------------------------------------------------
$__biliScriptDir = Split-Path -Parent $PSCommandPath
$Root = $__biliScriptDir
$__biliRootProbe = $__biliScriptDir
while ($__biliRootProbe) {
    if (Test-Path -LiteralPath (Join-Path $__biliRootProbe 'lib\paths.ps1')) { $Root = $__biliRootProbe; break }
    $__biliRootParent = Split-Path -Parent $__biliRootProbe
    if (-not $__biliRootParent -or $__biliRootParent -eq $__biliRootProbe) { break }
    $__biliRootProbe = $__biliRootParent
}
$__biliPathsFile = Join-Path $Root 'lib\paths.ps1'
if (Test-Path -LiteralPath $__biliPathsFile) { . $__biliPathsFile } else {
    function Get-BiliScriptPath { param([string]$Name, [string]$Root = '') if (-not $Root) { $Root = $script:Root }; Join-Path $Root $Name }
}
. (Join-Path $Root 'lib\atomic-file.ps1')
$Cfg = [System.IO.File]::ReadAllText((Join-Path $Root 'config.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$DataRoot = [string]$Cfg.DataRoot
$LogDir = Join-Path $DataRoot $Cfg.Dirs.Log
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }

# Two lock groups: anything that drives the collector browser must serialise
# (one profile, one CDP port), while backup/cold only touch the disk and can run
# alongside a collection instead of being refused.
$diskJob = $Mode -in @('backup', 'cold')
$watchJob = ($Mode -eq 'watchups')
$LockFile = Join-Path $Root $(if ($diskJob) { 'run-backup.lock' } else { 'run.lock' })
# Separate status slots for the same reason: a backup finishing must not
# overwrite the "collecting favourites" state the user is watching.
$StatusFile = Join-Path $Root $(if ($diskJob) { 'status-backup.json' } elseif ($watchJob) { 'status-watchups.json' } else { 'status.json' })
$PsExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

# When launched from a PowerShell 7 host, PSModulePath points at PS7 modules and
# the child Windows PowerShell 5.1 then cannot autoload its own cmdlets. Put the
# 5.1 module roots back at the front of the list before spawning anything.
$v51Modules = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\Modules'
foreach ($modRoot in @($v51Modules, (Join-Path $env:ProgramFiles 'WindowsPowerShell\Modules'))) {
    if ($env:PSModulePath -notlike ('*' + $modRoot + '*')) {
        $env:PSModulePath = $modRoot + ';' + $env:PSModulePath
    }
}

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$runLog = Join-Path $LogDir ("run-$Mode-$stamp.log")

function Write-Status {
    param([hashtable]$Data)
    try {
        $Data['updated'] = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        [void](Write-BiliJsonAtomic -Path $StatusFile -Value $Data -Depth 4)
    } catch { }
}

# Optional completion handshake for the scheduler kernel. Manual invocations
# omit both arguments and behave exactly as before. The id is restricted to a
# simple token and the result directory must be absolute; the file name is
# derived solely from the validated id.
$script:KernelResultFile = ''
$script:KernelResultWriteFailed = $false
$script:KernelResultWriteError = ''
if ($KernelRunId -and ($KernelRunId -match '^[A-Za-z0-9][A-Za-z0-9-]{0,79}$') -and
    $KernelResultDir -and [System.IO.Path]::IsPathRooted($KernelResultDir)) {
    $script:KernelResultFile = Join-Path $KernelResultDir ($KernelRunId + '.json')
}
function Write-KernelResult {
    param(
        [string]$State,
        [int]$ExitCode,
        [int]$AttemptCount,
        [string]$RunStartedAt = '',
        [string]$Message = ''
    )
    if (-not $script:KernelResultFile) { return }
    try {
        if (-not $RunStartedAt) { $RunStartedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') }
        $result = [ordered]@{
            runId     = $KernelRunId
            mode      = $Mode
            state     = $State
            exit      = $ExitCode
            attempt   = $AttemptCount
            startedAt = $RunStartedAt
            endedAt   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            log       = $runLog
            message   = $Message
        }
        [void](Write-BiliJsonAtomic -Path $script:KernelResultFile -Value $result -Depth 4)
        return $true
    } catch {
        $script:KernelResultWriteFailed = $true
        $script:KernelResultWriteError = $_.Exception.Message
        try { Add-RunLog ('kernel result write failed: ' + $_.Exception.Message) } catch { }
        return $false
    }
}

# Wrapper progress lines used to vanish: a scheduled task discards our stdout,
# and the run log only held the child's output. That is how a ten-minute gap
# before the first collector line (2026-10-29 04:00) became unexplainable.
# Keep our own lines and prepend them to the captured child output instead.
$script:WrapperLines = New-Object System.Collections.Generic.List[string]
function Add-RunLog {
    param([string]$Text)
    $script:WrapperLines.Add(('{0} [WRAP] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Text))
}

function Test-NetworkReachable {
    # curl.exe first: a Windows PowerShell 5.1 process on this machine cannot
    # open an outbound TCP socket (connect dies with "access denied by socket
    # permissions" after ~30s), while a curl.exe child connects immediately.
    # Invoke-WebRequest is the second opinion, because .NET's HTTP stack is not
    # always blocked the same way. Either one succeeding counts as reachable.
    param([string]$Target = 'https://api.bilibili.com/x/web-interface/nav', [int]$TimeoutSec = 8)
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (Test-Path $curl) {
        try {
            $code = ('{0}' -f (& $curl -s -o NUL --max-time $TimeoutSec -w '%{http_code}' $Target 2>$null | Out-String)).Trim()
            if ($code -match '^[1-5][0-9][0-9]$') { return $true }
        } catch { }
    }
    try {
        $status = [int](Invoke-WebRequest -Uri $Target -UseBasicParsing -TimeoutSec $TimeoutSec).StatusCode
        if ($status -ge 100) { return $true }
    } catch { }
    return $false
}

function Wait-CollectorNetwork {
    # Never block a working network, never loop forever on a dead one.
    param([int]$MaxSec = 300, [int]$IntervalSec = 15)
    if ($MaxSec -le 0) { return $true }
    $deadline = (Get-Date).AddSeconds($MaxSec)
    $probe = 0
    while ($true) {
        $probe++
        if (Test-NetworkReachable) {
            if ($probe -gt 1) { Add-RunLog ("network reachable after {0} probe(s)" -f $probe) }
            return $true
        }
        $left = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
        if ($left -le 0) {
            Add-RunLog ("network still unreachable after {0}s; starting anyway" -f $MaxSec)
            return $false
        }
        $nap = [Math]::Min($IntervalSec, $left)
        Add-RunLog ("network unreachable (probe {0}); retrying in {1}s" -f $probe, $nap)
        Start-Sleep -Seconds $nap
    }
}

function Get-TargetScript {
    switch ($Mode) {
        'history' { return @{ File = (Get-BiliScriptPath -Name 'collect.ps1' -Root $Root); Args = '-MaxPages 20' } }
        'dynamic' { return @{ File = (Get-BiliScriptPath -Name 'collect.ps1' -Root $Root); Args = '-Dynamic' } }
        'fav'     { return @{ File = (Get-BiliScriptPath -Name 'collect.ps1' -Root $Root); Args = '-Fav -FavCheck -FavFreshPages 1 -FavRollPages 4' } }
        'favq'    { return @{ File = (Get-BiliScriptPath -Name 'collect.ps1' -Root $Root); Args = '-Fav -FavIncremental' } }
        'follow'  { return @{ File = (Get-BiliScriptPath -Name 'collect.ps1' -Root $Root); Args = '-Follow' } }
        'backup'  { return @{ File = (Get-BiliScriptPath -Name 'backup-package.ps1' -Root $Root); Args = '' } }
        'cold'    { return @{ File = (Get-BiliScriptPath -Name 'backup-cold.ps1' -Root $Root); Args = '' } }
        'watchups' { return @{ File = (Get-BiliScriptPath -Name 'watch-ups.ps1' -Root $Root); Args = '' } }
    }
}

# ---- single instance lock -------------------------------------------------
# A crashed wrapper can leave an unheld lock file behind. lib\runlock.ps1
# probes the sharing mode first and only removes a lock nobody holds; a live
# run still wins with exit 9.
. (Join-Path $Root 'lib\runlock.ps1')
$lockInfo = Enter-RunTaskLock -Path $LockFile -Mode $Mode
if (-not $lockInfo) {
    Write-Host "another run holds the lock ($LockFile); exiting."
    [void](Write-KernelResult -State 'deferred' -ExitCode 9 -AttemptCount 0 -Message 'another run holds the lock')
    if ($script:KernelResultWriteFailed) { Write-Host ('FATAL: cannot persist kernel result for run ' + $KernelRunId); exit 1 }
    exit 9
}
$lock = $lockInfo.Stream
if ($lockInfo.Recovered) {
    Write-Host "recovered stale lock ($LockFile); previous owner: $($script:LastRecoveredLockText)"
}

try {
    $target = Get-TargetScript
    if (-not (Test-Path $target.File)) { throw ("missing target script: " + $target.File) }
    if ($Yes -and ($Mode -eq 'backup' -or $Mode -eq 'cold') -and $target.Args -notmatch '(^|\s)-Yes(\s|$)') {
        $target.Args = ($target.Args + ' -Yes').Trim()
    }

    # Refuse to start if some other process already has the collector browser
    # open. Never kill it: an earlier version did exactly that and destroyed a
    # 40-minute manual collection run.
    $profileDir = Join-Path $DataRoot $Cfg.Dirs.Profile
    $busy = @(Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" |
              Where-Object { $_.CommandLine -and $_.CommandLine -like ('*' + $profileDir + '*') })
    if ($busy.Count -gt 0 -and $Mode -notin @('backup', 'cold')) {
        # Do NOT write status.json here: the run that owns that browser is very
        # likely still going, and overwriting its "running" with "fail" makes the
        # tray report a failure for a job that is fine.
        Write-Host 'collector browser already in use; exiting without touching it.'
        [void](Write-KernelResult -State 'deferred' -ExitCode 8 -AttemptCount 0 -Message 'collector browser already in use')
        if ($script:KernelResultWriteFailed) { Write-Host ('FATAL: cannot persist kernel result for run ' + $KernelRunId); exit 1 }
        exit 8
    }

    $attempt = 0
    $exitCode = 1
    $startedAt = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')

    while ($attempt -lt [Math]::Max(1, $Retries + 1)) {
        $attempt++
        Write-Status @{ mode = $Mode; state = 'running'; attempt = $attempt; exit = $null; started = $startedAt; message = 'running'; log = $runLog }

        Add-RunLog ("attempt {0}/{1} mode={2}" -f $attempt, ($Retries + 1), $Mode)
        if (-not $diskJob) { $null = Wait-CollectorNetwork -MaxSec $NetWaitSec -IntervalSec 15 }

        $errFile = $runLog + '.err'
        if ($Mode -eq 'watchups') {
            # watch-ups.ps1 opens sockets. On this machine a powershell.exe
            # -File process gets WSAEACCES on connect while -Command works, so
            # this one mode is launched through a command line instead.
            $argString = '-NoProfile -ExecutionPolicy Bypass -Command "& ''{0}''"' -f $target.File
        } else {
            $argString = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $target.File
        }
        if ($target.Args) { $argString = $argString + ' ' + $target.Args }

        # System.Diagnostics rather than Start-Process -PassThru: the latter can
        # hand back a process object with no retained handle, leaving ExitCode
        # null and making every successful run look like a failure.
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $PsExe
        $psi.Arguments = $argString
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.CreateNoWindow = $true
        $psi.WorkingDirectory = $Root

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()

        $timeoutMs = [int]($TimeoutMinutes * 60 * 1000)
        $finished = $proc.WaitForExit($timeoutMs)
        if (-not $finished) {
            Write-Host ("timeout after {0} min, killing pid {1}" -f $TimeoutMinutes, $proc.Id)
            & taskkill.exe /PID $proc.Id /T /F 2>&1 | Out-Null
            Start-Sleep -Seconds 3
            $exitCode = 124
        } else {
            $proc.WaitForExit()
            if ($null -ne $proc.ExitCode) { $exitCode = [int]$proc.ExitCode } else { $exitCode = 1 }
        }

        # drain and persist the captured output (our own progress lines first)
        try {
            $stdout = ''
            if ($outTask.Wait(10000)) { $stdout = $outTask.Result }
            $stderr = ''
            if ($errTask.Wait(10000)) { $stderr = $errTask.Result }
            $head = ''
            if ($script:WrapperLines.Count -gt 0) { $head = (($script:WrapperLines -join "`r`n") + "`r`n") }
            [System.IO.File]::WriteAllText($runLog, ($head + $stdout), (New-Object System.Text.UTF8Encoding($false)))
            [System.IO.File]::WriteAllText($errFile, $stderr, (New-Object System.Text.UTF8Encoding($false)))
        } catch { }
        $proc.Dispose()

        # Only clean up after OUR process was force-killed on timeout. Killing
        # browsers by path alone would also murder an unrelated manual run.
        if ($exitCode -eq 124) {
            $stale = @(Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" |
                       Where-Object { $_.CommandLine -and $_.CommandLine -like ('*' + $DataRoot + '*') })
            foreach ($s in $stale) { try { Stop-Process -Id $s.ProcessId -Force -ErrorAction SilentlyContinue } catch { } }
            if ($stale.Count -gt 0) { Write-Host ("cleaned {0} browser process(es) after timeout" -f $stale.Count) }
        }

        if ($exitCode -eq 0) { break }
        if ($attempt -le $Retries) {
            Write-Host ("attempt {0} failed (exit {1}); retrying in {2}s" -f $attempt, $exitCode, $RetryDelaySec)
            Start-Sleep -Seconds $RetryDelaySec
        }
    }

    $tail = ''
    if (Test-Path $runLog) {
        # we now persist the captured output ourselves, so it is UTF-8
        $tail = (Get-Content $runLog -Encoding UTF8 -Tail 3) -join ' | '
    }
    [void](Write-KernelResult -State $(if ($exitCode -eq 0) { 'ok' } else { 'fail' }) -ExitCode $exitCode -AttemptCount $attempt -RunStartedAt $startedAt -Message $tail)
    if ($script:KernelResultWriteFailed) {
        # Do not leave a green status.json when the kernel did not
        # acknowledge the result; it will retry or eventually fail this run.
        Write-Status @{
            mode    = $Mode
            state   = 'fail'
            attempt = $attempt
            exit    = 1
            started = $startedAt
            ended   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            message = ('kernel result not acknowledged: ' + $script:KernelResultWriteError)
            log     = $runLog
        }
        Write-Host ('FATAL: cannot persist kernel result for run ' + $KernelRunId + '; worker outcome was not acknowledged')
        exit 1
    }
    Write-Status @{
        mode    = $Mode
        state   = $(if ($exitCode -eq 0) { 'ok' } else { 'fail' })
        attempt = $attempt
        exit    = $exitCode
        started = $startedAt
        ended   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        message = $tail
        log     = $runLog
    }
    Write-Host ("done: mode={0} exit={1} attempts={2}" -f $Mode, $exitCode, $attempt)
    exit $exitCode
}
catch {
    Write-Status @{ mode = $Mode; state = 'fail'; attempt = 0; exit = 1; started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'); message = $_.Exception.Message; log = $runLog }
    [void](Write-KernelResult -State 'fail' -ExitCode 1 -AttemptCount 0 -Message $_.Exception.Message)
    Write-Host ("FATAL: " + $_.Exception.Message)
    exit 1
}
finally {
    # Last line of defence: if we ever leave without writing a terminal state,
    # status.json stays "running" forever, the tray keeps showing a job that is
    # not there, and the lock blocks every later run.
    try {
        if (Test-Path $StatusFile) {
            $cur = [System.IO.File]::ReadAllText($StatusFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            if ([string]$cur.state -eq 'running') {
                Write-Status @{
                    mode    = $Mode
                    state   = 'fail'
                    attempt = $(if ($attempt) { $attempt } else { 0 })
                    exit    = $(if ($exitCode) { $exitCode } else { 1 })
                    started = $(if ($startedAt) { $startedAt } else { (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') })
                    ended   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                    message = 'wrapper exited without writing a final status'
                    log     = $runLog
                }
            }
        }
    } catch { }
    if ($lock) { $lock.Dispose() }
    if (Test-Path $LockFile) { Remove-Item $LockFile -Force -ErrorAction SilentlyContinue }
}
