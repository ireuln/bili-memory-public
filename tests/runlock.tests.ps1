#requires -version 5.1
<#
  Behaviour tests for lib\runlock.ps1. No network, no scheduled tasks, and all
  files live under $env:TEMP for the duration of each test.
#>

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'lib\runlock.ps1')

Describe 'Enter-RunTaskLock' {
    It 'creates a fresh lock and writes owner metadata' {
        $dir = Join-Path $env:TEMP ('bili-runlock-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $path = Join-Path $dir 'run.lock'
        try {
            $got = Enter-RunTaskLock -Path $path -Mode history
            $got | Should Not BeNullOrEmpty
            $got.Recovered | Should Be $false
            $got.Stream | Should Not BeNullOrEmpty
            $meta = $got.OwnerText | ConvertFrom-Json
            [int]$meta.pid | Should Be $PID
            $meta.mode | Should Be 'history'
            $got.Stream.Dispose()
        } finally {
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses to steal a lock that is actively held' {
        $dir = Join-Path $env:TEMP ('bili-runlock-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $path = Join-Path $dir 'run.lock'
        $held = $null
        try {
            $held = Enter-RunTaskLock -Path $path -Mode history
            $second = Enter-RunTaskLock -Path $path -Mode favq
            $second | Should BeNullOrEmpty
            Test-Path -LiteralPath $path | Should Be $true
            $held.Stream.Dispose()
        } finally {
            if ($held -and $held.Stream) { $held.Stream.Dispose() }
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'reclaims a leftover lock after its owner is gone' {
        $dir = Join-Path $env:TEMP ('bili-runlock-' + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $dir | Out-Null
        $path = Join-Path $dir 'run.lock'
        $first = $null
        $second = $null
        try {
            $first = Enter-RunTaskLock -Path $path -Mode history
            $oldPid = $PID
            $first.Stream.Dispose()
            # The file is now the crash leftover we saw in production.
            Test-Path -LiteralPath $path | Should Be $true
            $second = Enter-RunTaskLock -Path $path -Mode dynamic
            $second | Should Not BeNullOrEmpty
            $second.Recovered | Should Be $true
            $meta = $second.OwnerText | ConvertFrom-Json
            $meta.mode | Should Be 'dynamic'
            [int]$meta.pid | Should Be $oldPid
        } finally {
            if ($first -and $first.Stream) { $first.Stream.Dispose() }
            if ($second -and $second.Stream) { $second.Stream.Dispose() }
            Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
