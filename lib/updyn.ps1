#requires -version 5.1
# Pure helpers for collect.ps1 -UpDynamics. Dot-sourced by collect.ps1 and by
# tests/updyn.tests.ps1 so the target merge and the persistence primitives can
# be exercised without a browser. ASCII only (Windows PowerShell 5.1 safe).

function Get-UpDynTargets {
    [CmdletBinding()]
    param([string]$FollowFile, [switch]$All, [int]$Max = 0)
    $out = New-Object System.Collections.ArrayList
    if (-not (Test-Path -LiteralPath $FollowFile)) { return @() }
    $spTag = ([string]([char]0x7279)) + ([string]([char]0x522b)) + ([string]([char]0x5173)) + ([string]([char]0x6ce8))
    $seen = @{}
    foreach ($line in [System.IO.File]::ReadLines($FollowFile, [System.Text.Encoding]::UTF8)) {
        if (-not $line.Trim()) { continue }
        try { $m = $line | ConvertFrom-Json } catch { continue }
        $mid = [string]$m.mid
        if (-not $mid) { continue }
        $isSp = ([string]$m.tag -eq $spTag)
        if (-not $isSp) { try { if ([int]$m.tagid -eq -10) { $isSp = $true } } catch { } }
        if ($All -or $isSp) {
            if (-not $seen.ContainsKey($mid)) {
                $seen[$mid] = $out.Count
                [void]$out.Add([pscustomobject]@{ mid = $mid; uname = [string]$m.uname; isSpecial = [bool]$isSp; tag = [string]$m.tag })
            } elseif ($isSp -and -not $out[[int]$seen[$mid]].isSpecial) {
                # Same mid can appear in several groups: any special row wins,
                # even when the special row comes after a topic-group row.
                $out[[int]$seen[$mid]].isSpecial = $true
            }
        }
    }
    $arr = @($out.ToArray())
    if ($Max -gt 0 -and $Max -lt $arr.Count) { $arr = @($arr | Select-Object -First $Max) }
    return $arr
}

function Write-UpDynRows {
    [CmdletBinding()]
    param([string]$Path, [string]$Text, $Encoding)
    # Throws on failure: the caller must decide what a failed append means for
    # its counters and snapshot. Never swallow the error here.
    [System.IO.File]::AppendAllText($Path, $Text, $Encoding)
}

function Write-UpDynSnapshot {
    [CmdletBinding()]
    param([string]$Dir, [string]$Mid, [string]$Json, $Encoding)
    $dest = Join-Path $Dir ($Mid + '.json')
    $tmp = Join-Path $Dir ('.updyn-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [System.IO.File]::WriteAllText($tmp, $Json, $Encoding)
        if ([System.IO.File]::Exists($dest)) { [System.IO.File]::Replace($tmp, $dest, [NullString]::Value) } else { [System.IO.File]::Move($tmp, $dest) }
        return $dest
    } catch {
        try { if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force } } catch { }
        throw
    }
}
