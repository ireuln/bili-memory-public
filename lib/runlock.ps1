#requires -version 5.1
<#
  Single-instance lock for run-task.ps1.

  A plain FileMode.CreateNew lock survives a crashed wrapper forever. If the
  file exists but nobody holds an exclusive handle, it is stale and can be
  reclaimed. An actually held lock is never removed: FileShare.None denies the
  probe below and the caller gets $null (busy, exit 9).

  Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less scripts
  using the machine code page.
#>

function Enter-RunTaskLock {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [string]$Mode = '',
        [int]$StaleRetries = 3
    )

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    for ($try = 0; $try -le $StaleRetries; $try++) {
        try {
            $stream = [System.IO.File]::Open(
                $Path,
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
            $meta = ''
            try {
                $meta = [ordered]@{
                    pid     = $PID
                    mode    = $Mode
                    started = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
                } | ConvertTo-Json -Compress
                $bytes = $utf8.GetBytes($meta)
                $stream.Write($bytes, 0, $bytes.Length)
                $stream.Flush()
            } catch { }
            return [pscustomobject]@{ Stream = $stream; Recovered = ($try -gt 0); OwnerText = $meta; StaleText = '' }
        } catch {
            $isSharingOrExists = $_.Exception -is [System.IO.IOException]
            if (-not $isSharingOrExists -and $_.Exception.InnerException) {
                $isSharingOrExists = $_.Exception.InnerException -is [System.IO.IOException]
            }
            if (-not $isSharingOrExists) { throw }
            if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
                # The owner removed it between our CreateNew and probe; retry.
                continue
            }

            # Probe with the same exclusive sharing mode. Success means no live
            # owner holds the file; sharing violation means a real run is active.
            $probe = $null
            $staleText = ''
            try {
                $probe = [System.IO.File]::Open(
                    $Path,
                    [System.IO.FileMode]::Open,
                    [System.IO.FileAccess]::ReadWrite,
                    [System.IO.FileShare]::None
                )
                try {
                    if ($probe.Length -gt 0) {
                        $buf = New-Object byte[] ([int][Math]::Min(4096L, $probe.Length))
                        $read = $probe.Read($buf, 0, $buf.Length)
                        if ($read -gt 0) { $staleText = $utf8.GetString($buf, 0, $read) }
                    }
                } catch { }
            } catch {
                return $null
            } finally {
                if ($probe) { $probe.Dispose() }
            }

            try {
                [System.IO.File]::Delete($Path)
            } catch {
                # A competing contender may have removed or recreated it first.
                Start-Sleep -Milliseconds 100
                continue
            }
            $script:LastRecoveredLockText = $staleText
        }
    }
    return $null
}
