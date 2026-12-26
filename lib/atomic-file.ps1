#requires -version 5.1
<#
  Small durability helpers shared by the tray kernel and run-task.

  Contract:
    - callers pass the complete text; there is no read-modify-write here
    - bytes are flushed to disk before the destination is replaced
    - a previous valid destination is kept as <file>.bak
    - failures are thrown to the caller (never silently discarded)

  Keep this file ASCII-only: Windows PowerShell 5.1 reads BOM-less scripts
  using the machine code page.
#>

function Write-BiliTextAtomic {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Text,
        [System.Text.Encoding]$Encoding,
        [int]$Retries = 20,
        [int]$RetryDelayMs = 50
    )

    if (-not $Encoding) { $Encoding = New-Object System.Text.UTF8Encoding($false) }
    $full = [System.IO.Path]::GetFullPath($Path)
    $dir = [System.IO.Path]::GetDirectoryName($full)
    if (-not [System.IO.Directory]::Exists($dir)) {
        [void][System.IO.Directory]::CreateDirectory($dir)
    }
    $leaf = [System.IO.Path]::GetFileName($full)
    $tmp = [System.IO.Path]::Combine($dir, ('.' + $leaf + '.tmp.' + [guid]::NewGuid().ToString('N')))
    $bak = $full + '.bak'
    $bytes = $Encoding.GetBytes($Text)
    $lastError = $null

    for ($try = 0; $try -le [Math]::Max(0, $Retries); $try++) {
        $stream = $null
        try {
            $stream = [System.IO.File]::Open(
                $tmp,
                [System.IO.FileMode]::CreateNew,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::None
            )
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
            $stream.Dispose()
            $stream = $null

            if ([System.IO.File]::Exists($full)) {
                # File.Replace keeps the old destination as .bak and swaps in
                # the already-flushed temp file in one filesystem operation.
                [System.IO.File]::Replace($tmp, $full, $bak)
            } else {
                [System.IO.File]::Move($tmp, $full)
            }
            return $full
        } catch {
            $lastError = $_
            if ($stream) { try { $stream.Dispose() } catch { }; $stream = $null }
            if ([System.IO.File]::Exists($tmp)) {
                try { [System.IO.File]::Delete($tmp) } catch { }
            }
            if ($try -lt $Retries) {
                Start-Sleep -Milliseconds ([Math]::Max(1, $RetryDelayMs))
            }
        }
    }
    throw ('atomic write failed for ' + $full + ': ' + $lastError.Exception.Message)
}

function Write-BiliJsonAtomic {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value,
        [int]$Depth = 12,
        [int]$Retries = 20,
        [int]$RetryDelayMs = 50
    )
    $json = ($Value | ConvertTo-Json -Depth $Depth)
    return (Write-BiliTextAtomic -Path $Path -Text $json -Retries $Retries -RetryDelayMs $RetryDelayMs)
}
