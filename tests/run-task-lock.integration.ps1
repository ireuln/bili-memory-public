#requires -version 5.1
<#
  End-to-end tests for run-task.ps1's stale lock recovery. A temporary
  directory gets a copy of wrapper + lock helper, a minimal config and a stub
  backup-package.ps1. Nothing in the real archive or project root is touched.
#>

$root = Split-Path -Parent $PSScriptRoot
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

function New-RunTaskFixture {
    $dir = Join-Path $env:TEMP ('bili-runtask-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $dir 'lib') -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $root 'scripts\run-task.ps1') -Destination (Join-Path $dir 'run-task.ps1')
    Copy-Item -LiteralPath (Join-Path $root 'lib\runlock.ps1') -Destination (Join-Path $dir 'lib\runlock.ps1')
    Copy-Item -LiteralPath (Join-Path $root 'lib\atomic-file.ps1') -Destination (Join-Path $dir 'lib\atomic-file.ps1')
    $data = Join-Path $dir 'data'
    New-Item -ItemType Directory -Path $data -Force | Out-Null
    $cfg = [ordered]@{ DataRoot = $data; Dirs = [ordered]@{ Log = 'logs'; Profile = 'profile' } } | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText((Join-Path $dir 'config.json'), $cfg, (New-Object System.Text.UTF8Encoding($false)))
    $marker = Join-Path $data 'stub-called.txt'
    $stub = @(
        '$ErrorActionPreference = ''Stop''',
        ('[System.IO.File]::WriteAllText(''' + $marker + ''', ''called'', (New-Object System.Text.UTF8Encoding($false)))'),
        'exit 0'
    ) -join "`r`n"
    [System.IO.File]::WriteAllText((Join-Path $dir 'backup-package.ps1'), $stub, (New-Object System.Text.UTF8Encoding($false)))
    return [pscustomobject]@{ Dir = $dir; Marker = $marker; Lock = (Join-Path $dir 'run-backup.lock'); Status = (Join-Path $dir 'status-backup.json') }
}

function Invoke-RunTaskFixture {
    param([string]$Dir)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ps
    $psi.Arguments = ('-NoProfile -ExecutionPolicy Bypass -File "{0}" -Mode backup -Retries 0' -f (Join-Path $Dir 'run-task.ps1'))
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(30000)) {
        try { $p.Kill() } catch { }
        throw 'run-task fixture timed out'
    }
    $out = $outTask.Result
    $err = $errTask.Result
    $code = $p.ExitCode
    $p.Dispose()
    return [pscustomobject]@{ Code = $code; Out = $out; Err = $err }
}

Describe 'run-task stale lock integration' {
    It 'reclaims an unheld leftover lock and runs the job' {
        $f = New-RunTaskFixture
        try {
            [System.IO.File]::WriteAllText($f.Lock, '{"pid":999999,"mode":"history","started":"2026-12-17 10:23:08"}')
            $r = Invoke-RunTaskFixture -Dir $f.Dir
            $r.Code | Should Be 0
            $r.Out | Should Match 'recovered stale lock'
            Test-Path -LiteralPath $f.Marker | Should Be $true
            Test-Path -LiteralPath $f.Lock | Should Be $false
            $st = Get-Content -LiteralPath $f.Status -Raw -Encoding UTF8 | ConvertFrom-Json
            $st.state | Should Be 'ok'
            [int]$st.exit | Should Be 0
        } finally {
            Remove-Item -LiteralPath $f.Dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'leaves an actively held lock alone and exits 9' {
        $f = New-RunTaskFixture
        $held = $null
        try {
            $held = [System.IO.File]::Open($f.Lock, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
            $r = Invoke-RunTaskFixture -Dir $f.Dir
            $r.Code | Should Be 9
            $r.Out | Should Match 'another run holds the lock'
            Test-Path -LiteralPath $f.Marker | Should Be $false
            Test-Path -LiteralPath $f.Lock | Should Be $true
        } finally {
            if ($held) { $held.Dispose() }
            Remove-Item -LiteralPath $f.Dir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}
