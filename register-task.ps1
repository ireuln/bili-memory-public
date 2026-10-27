#requires -version 5.1
<#
  Register the archive automation. Everything goes through run-task.ps1 so each
  scheduled run gets the lock, timeout, retry and status.json treatment.

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\register-task.ps1
    ... -File .\register-task.ps1 -Unregister
    ... -File .\register-task.ps1 -Tray          (add tray to user startup)
#>
[CmdletBinding()]
param(
    [switch]$Unregister,
    [switch]$Tray,
    [switch]$Yes,
    [string]$Sampling = 'off'
)

$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSCommandPath
$Runner = Join-Path $Root 'run-task.ps1'
$PsExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
if (-not (Test-Path $Runner)) { throw "run-task.ps1 missing next to this script" }

$Tasks = @(
    @{ Name = 'DSH-BiliHistory'; Mode = 'history'; Time = '04:00'; Timeout = 60; Desc = 'Collect Bilibili watch history (daily).' },
    @{ Name = 'DSH-BiliFavs';    Mode = 'fav';     Time = '05:00'; Timeout = 90; Desc = 'Refresh Bilibili favorites + invalid timeline (weekly, Sunday).' },
    @{ Name = 'DSH-BiliFollows'; Mode = 'follow';  Time = '05:40'; Timeout = 30; Desc = 'Refresh follow groups / special follows / recent top uploaders (weekly, Sunday).' },
    @{ Name = 'DSH-BiliBackup';  Mode = 'backup';  Time = '06:00'; Timeout = 30; Desc = 'Build encrypted archive snapshot (weekly, Sunday).' }
)

if ($Unregister) {
    foreach ($t in $Tasks) {
        if (Get-ScheduledTask -TaskName $t.Name -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $t.Name -Confirm:$false
            Write-Host ("removed: " + $t.Name)
        }
    }
    if (Get-ScheduledTask -TaskName 'DSH-BiliSample' -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName 'DSH-BiliSample' -Confirm:$false
        Write-Host 'removed: DSH-BiliSample'
    }
    exit 0
}

# ---- optional high-frequency sampling (OFF by default) -------------------
if ($Sampling -ne 'off') {
    $minutes = 0
    if (-not [int]::TryParse($Sampling, [ref]$minutes) -or $minutes -lt 15) {
        Write-Host 'Sampling needs a whole number of minutes, 15 or more. Example: -Sampling 30' -ForegroundColor Red
        Write-Host 'Nothing was changed.' -ForegroundColor Red
        exit 2
    }
    $perDay = [int](1440 / $minutes)
    Write-Host ''
    Write-Host '================ WARNING ================' -ForegroundColor Yellow
    Write-Host ("Enabling resident sampling every {0} minutes." -f $minutes) -ForegroundColor Yellow
    Write-Host ("That is {0} collection runs per day, versus 1 with the default setup." -f $perDay) -ForegroundColor Yellow
    Write-Host 'RISK: every run hits the same non-public endpoint. Higher frequency' -ForegroundColor Yellow
    Write-Host '      raises the chance of rate limiting, temporary blocks, or the' -ForegroundColor Yellow
    Write-Host '      platform invalidating your session. There is no guarantee that' -ForegroundColor Yellow
    Write-Host '      a blocked account is recoverable by this tool.' -ForegroundColor Yellow
    Write-Host 'GAIN: finer progress samples, so you can tell replays and drop-off' -ForegroundColor Yellow
    Write-Host '      points apart. Nothing more is collected per run.' -ForegroundColor Yellow
    Write-Host ('Turn it off with: -Sampling off') -ForegroundColor Yellow
    Write-Host '=========================================' -ForegroundColor Yellow
    Write-Host ''
    $reply = 'n'
    if ($Yes) { $reply = 'y' } else { $reply = Read-Host 'Type YES to enable' }
    if ($reply -ne 'YES' -and $reply -ne 'y') {
        Write-Host 'cancelled; sampling stays disabled.' -ForegroundColor Green
        exit 0
    }

    $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode history -TimeoutMinutes 10 -Retries 0' -f $Runner
    $action = New-ScheduledTaskAction -Execute $PsExe -Argument $argLine -WorkingDirectory $Root
    $trigger = New-ScheduledTaskTrigger -Once -At ((Get-Date).Date.AddMinutes($minutes)) `
        -RepetitionInterval (New-TimeSpan -Minutes $minutes) `
        -RepetitionDuration ([TimeSpan]::FromDays(3650))
    $settings2 = New-ScheduledTaskSettingsSet `
        -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -MultipleInstances IgnoreNew
    $sampPrincipal = New-ScheduledTaskPrincipal -UserId ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME) -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName 'DSH-BiliSample' -Action $action -Trigger $trigger `
        -Settings $settings2 -Principal $sampPrincipal -Force `
        -Description ("High-frequency history sampling every {0} min. Risk: rate limiting / session invalidation." -f $minutes) | Out-Null
    Write-Host ("registered DSH-BiliSample: every {0} min" -f $minutes) -ForegroundColor Green
    exit 0
}

if (Get-ScheduledTask -TaskName 'DSH-BiliSample' -ErrorAction SilentlyContinue) {
    Disable-ScheduledTask -TaskName 'DSH-BiliSample' | Out-Null
    Write-Host 'DSH-BiliSample exists but is disabled.'
}

$principal = New-ScheduledTaskPrincipal -UserId ("{0}\{1}" -f $env:USERDOMAIN, $env:USERNAME) -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet `
    -StartWhenAvailable `
    -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 120) `
    -MultipleInstances IgnoreNew

foreach ($t in $Tasks) {
    $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" -Mode {1} -TimeoutMinutes {2}' -f $Runner, $t.Mode, $t.Timeout
    $action = New-ScheduledTaskAction -Execute $PsExe -Argument $argLine -WorkingDirectory $Root
    if ($t.Name -eq 'DSH-BiliHistory') {
        $trigger = New-ScheduledTaskTrigger -Daily -At $t.Time
    } else {
        $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At $t.Time
    }
    Register-ScheduledTask -TaskName $t.Name -Action $action -Trigger $trigger `
        -Settings $settings -Principal $principal -Description $t.Desc -Force | Out-Null
    $info = Get-ScheduledTask -TaskName $t.Name
    $next = (Get-ScheduledTaskInfo -TaskName $t.Name).NextRunTime
    Write-Host ("registered {0,-16} mode={1,-7} next={2}" -f $info.TaskName, $t.Mode, $next)
}

if ($Tray) {
    $Cfg = [System.IO.File]::ReadAllText((Join-Path $Root 'config.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $trayName = if ($Cfg.TrayShortcutName) { [string]$Cfg.TrayShortcutName } else { 'bili-tray.lnk' }
    $startup = [Environment]::GetFolderPath('Startup')
    $lnk = Join-Path $startup $trayName
    $sh = New-Object -ComObject WScript.Shell
    $s = $sh.CreateShortcut($lnk)
    $s.TargetPath = $PsExe
    $s.Arguments = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + (Join-Path $Root 'tray.ps1') + '"'
    $s.WorkingDirectory = $Root
    $s.Description = 'Bilibili archive tray indicator'
    $s.Save()
    Write-Host ("tray shortcut: " + $lnk)
}
