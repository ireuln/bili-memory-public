#requires -version 5.1
<#
  Local file bridge: inbox export files -> idempotent importer -> durable receipts.

  Default invocation performs one pass and exits. -Watch keeps one bridge process
  alive, polling at a bounded interval. It never talks to the browser, never
  reads browser state and never deletes inbox files itself; the importer owns
  archive writes and moves a successfully processed export into the archive.
  ASCII-only for Windows PowerShell 5.1.
#>
[CmdletBinding()]
param(
    [string]$InboxDir = (Join-Path $env:USERPROFILE 'Downloads'),
    [string]$Archive = '',
    [string]$DoneDir = '',
    [string]$StateDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'bridge-runtime'),
    [string]$Importer = '',
    [int]$SettleSeconds = 5,
    [switch]$Watch,
    [int]$IntervalSeconds = 30,
    [int]$MaxImportAttempts = 12,
    [int]$RetryBaseSeconds = 60,
    [int]$RetryMaxSeconds = 900,
    [int]$ParentPid = 0,
    [string]$MutexName = 'Local\BiliImpressionArchiveBridge',
    [switch]$Json
)
if ([string]::IsNullOrWhiteSpace($Archive)) { $Archive = Join-Path $env:USERPROFILE 'B站归档' }
if (-not $Importer) { $Importer = Join-Path $PSScriptRoot 'bridge\import-export.ps1' }
if ([string]::IsNullOrWhiteSpace($DoneDir)) { $DoneDir = Join-Path $Archive '导出\已导入' }

$ErrorActionPreference = 'Stop'
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'lib\atomic-file.ps1')

function Get-BridgeState {
    param([string]$StateDir)
    $path = Join-Path $StateDir 'bridge-state.json'
    if (-not [System.IO.File]::Exists($path)) {
        return [pscustomobject][ordered]@{
            schemaVersion = 1
            updatedAt = $null
            pending = @()
            receipts = @()
            lastError = $null
        }
    }
    $raw = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    $state = $null
    $stateError = ''
    try {
        $state = $raw | ConvertFrom-Json
        if ($null -eq $state -or [int]$state.schemaVersion -ne 1) { $stateError = 'unsupported bridge state schema' }
    } catch {
        $stateError = $_.Exception.Message
    }
    if ($stateError) {
        # Losing the audit ledger is bad; staying permanently stuck is worse.
        # Quarantine the damaged JSON and rebuild. The archive itself is never
        # reset, and inbox files still exist so they can be imported again.
        $quarantine = $path + '.corrupt-' + (Get-Date).ToString('yyyyMMdd-HHmmss') + '-' + [guid]::NewGuid().ToString('N').Substring(0, 6)
        [System.IO.File]::Move($path, $quarantine)
        return [pscustomobject][ordered]@{
            schemaVersion = 1
            updatedAt = $null
            pending = @()
            receipts = @()
            lastError = 'bridge state corrupt and quarantined: ' + $stateError
        }
    }
    if ($null -eq $state.PSObject.Properties['pending']) { $state | Add-Member -NotePropertyName pending -NotePropertyValue @() }
    if ($null -eq $state.PSObject.Properties['receipts']) { $state | Add-Member -NotePropertyName receipts -NotePropertyValue @() }
    if ($null -eq $state.PSObject.Properties['lastError']) { $state | Add-Member -NotePropertyName lastError -NotePropertyValue $null }
    $state.pending = @($state.pending)
    $state.receipts = @($state.receipts)
    return $state
}

function Save-BridgeState {
    param([string]$StateDir, $State)
    $State.updatedAt = (Get-Date).ToString('o')
    [void](Write-BiliJsonAtomic -Path (Join-Path $StateDir 'bridge-state.json') -Value $State -Depth 10)
}

function Get-BridgeHash {
    param([string]$Path)
    # 不用 Get-FileHash：从 pwsh 7 启动 Windows PowerShell 5.1 时会继承 PS7 的
    # PSModulePath，Microsoft.PowerShell.Utility 无法自动加载，桥会一直报
    # "Get-FileHash 无法识别为 cmdlet"（2026-12-20 实测）。直接走 .NET，无模块依赖。
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $bytes = $sha.ComputeHash($stream)
    } finally {
        if ($stream) { $stream.Dispose() }
        $sha.Dispose()
    }
    return ([System.BitConverter]::ToString($bytes) -replace '-', '').ToLowerInvariant()
}

function Find-BridgeMovedFile {
    param([string]$DoneDir, [string]$Name)
    $done = $DoneDir
    $exact = Join-Path $done $Name
    if ([System.IO.File]::Exists($exact)) { return $exact }
    if (-not [System.IO.Directory]::Exists($done)) { return $null }
    $base = [System.IO.Path]::GetFileNameWithoutExtension($Name)
    $ext = [System.IO.Path]::GetExtension($Name)
    $match = @(Get-ChildItem -LiteralPath $done -Filter ($base + '.*' + $ext) -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match ('^' + [regex]::Escape($base) + '\.[0-9a-f]{8}' + [regex]::Escape($ext) + '$') } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1)
    if ($match.Count -gt 0) { return $match[0].FullName }
    return $null
}

function Add-BridgeReceipt {
    param($State, [hashtable]$Receipt)
    $list = New-Object System.Collections.Generic.List[object]
    foreach ($r in @($State.receipts)) { if ($r) { $list.Add($r) } }
    $list.Add([pscustomobject]$Receipt)
    Limit-BridgeReceipts -List $list
    $State.receipts = @($list.ToArray())
}

function Limit-BridgeReceipts {
    param($List)
    while ($List.Count -gt 200) {
        # Preserve terminal failures so an invalid inbox file is not retried
        # again after older successful receipts age out.
        $removeAt = -1
        for ($i = 0; $i -lt $List.Count; $i++) {
            if (-not [bool]$List[$i].terminal) { $removeAt = $i; break }
        }
        if ($removeAt -lt 0) { $removeAt = 0 }
        $List.RemoveAt($removeAt)
    }
}

function Invoke-BridgeRound {
    param(
        [string]$InboxDir, [string]$Archive, [string]$StateDir, [string]$Importer, [int]$SettleSeconds,
        [int]$MaxImportAttempts, [int]$RetryBaseSeconds, [int]$RetryMaxSeconds
    )
    if (-not [System.IO.File]::Exists($Importer)) { throw ('missing importer: ' + $Importer) }
    if (-not [System.IO.Directory]::Exists($StateDir)) { [void][System.IO.Directory]::CreateDirectory($StateDir) }
    $pendingDir = Join-Path $StateDir 'pending'
    if (-not [System.IO.Directory]::Exists($pendingDir)) { [void][System.IO.Directory]::CreateDirectory($pendingDir) }
    $roundResultPath = Join-Path $pendingDir ('round-' + [guid]::NewGuid().ToString('N') + '.result.json')
    $roundManifestPath = Join-Path $pendingDir ('round-' + [guid]::NewGuid().ToString('N') + '.txt')
    $state = Get-BridgeState -StateDir $StateDir
    $now = Get-Date
    $pendingList = New-Object System.Collections.Generic.List[object]
    foreach ($p in @($state.pending)) { if ($p) { $pendingList.Add($p) } }
    foreach ($p in $pendingList) {
        foreach ($name in @('attempts', 'nextAttemptAt', 'lastError', 'resultPath', 'sha256', 'bytes')) {
            if ($null -eq $p.PSObject.Properties[$name]) { $p | Add-Member -NotePropertyName $name -NotePropertyValue $null }
        }
    }

    # Resolve intents left by a previous crash before selecting new work.
    $stillPending = New-Object System.Collections.Generic.List[object]
    $priorResults = @{}
    $priorResultCleanup = New-Object System.Collections.Generic.List[string]
    foreach ($p in $pendingList) {
        $sourcePath = Join-Path $InboxDir ([string]$p.name)
        if ($p.resultPath -and [System.IO.File]::Exists([string]$p.resultPath)) {
            $priorKey = [string]$p.resultPath
            if (-not $priorResults.ContainsKey($priorKey)) {
                $loaded = $null
                try { $loaded = [System.IO.File]::ReadAllText($priorKey, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $loaded = $null }
                $priorResults[$priorKey] = $loaded
                $priorResultCleanup.Add($priorKey)
            }
            $priorResult = $priorResults[$priorKey]
            if ($priorResult -and [bool]$priorResult.ok) {
                $priorFile = $null
                foreach ($fr in @($priorResult.files)) { if ([string]$fr.name -eq [string]$p.name) { $priorFile = $fr; break } }
                if ($priorFile -and [string]$priorFile.status -eq 'imported') {
                    $warning = if ([int]$priorFile.invalid -gt 0) { [string]$priorFile.invalid + ' invalid records were skipped by importer' } else { '' }
                    Add-BridgeReceipt -State $state -Receipt @{
                        id = [string]$p.id; name = [string]$p.name; status = 'imported'; sha256 = [string]$p.sha256
                        bytes = [long]$p.bytes; createdAt = [string]$p.createdAt; completedAt = (Get-Date).ToString('o')
                        views = [int]$priorFile.views; added = [int]$priorFile.added; invalid = [int]$priorFile.invalid
                        destination = [string]$priorFile.destination; message = 'receipt recovered from completed importer result'; terminal = $false; warning = $warning
                    }
                    continue
                }
                if ($priorFile -and [string]$priorFile.status -eq 'skipped') {
                    # Leave the source in place; normal candidate handling below
                    # will record one terminal receipt bound to its current hash.
                    $stillPending.Add($p)
                    continue
                }
            }
        }
        if ([System.IO.File]::Exists($sourcePath)) { $stillPending.Add($p); continue }
        $moved = Find-BridgeMovedFile -DoneDir $DoneDir -Name ([string]$p.name)
        if ($moved) {
            Add-BridgeReceipt -State $state -Receipt @{
                id = [string]$p.id; name = [string]$p.name; status = 'reconciled'; sha256 = [string]$p.sha256
                bytes = [int]$p.bytes; createdAt = [string]$p.createdAt; completedAt = (Get-Date).ToString('o')
                views = $null; added = $null; invalid = $null; destination = $moved
                message = 'source moved before receipt; recovered from archive destination'; terminal = $false; warning = ''
            }
        } else {
            Add-BridgeReceipt -State $state -Receipt @{
                id = [string]$p.id; name = [string]$p.name; status = 'failed'; sha256 = [string]$p.sha256
                bytes = [int]$p.bytes; createdAt = [string]$p.createdAt; completedAt = (Get-Date).ToString('o')
                views = $null; added = $null; invalid = $null; destination = ''
                message = 'source vanished and no structured result or archive copy was found'; terminal = $true; warning = ''
            }
        }
    }
    $pendingList = $stillPending

    $candidates = @()
    if ([System.IO.Directory]::Exists($InboxDir)) {
        $candidates = @(Get-ChildItem -LiteralPath $InboxDir -Filter 'bili-impression-*.json' -File -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^bili-impression-(full|inc)-.+\.json$' -and $_.Length -gt 0 } |
            Where-Object { ($now - $_.LastWriteTime).TotalSeconds -ge $SettleSeconds } |
            Sort-Object LastWriteTime)
    }
    foreach ($file in $candidates) {
        $hash = $null
        try {
            $hash = Get-BridgeHash -Path $file.FullName
        } catch {
            try { [Console]::Error.WriteLine(('archive-bridge: cannot hash ' + $file.Name + ': ' + $_.Exception.Message)) } catch { }
            continue
        }
        $terminalFailure = $false
        foreach ($r in @($state.receipts)) {
            if ($r -and [bool]$r.terminal -and [string]$r.name -eq $file.Name -and [string]$r.sha256 -eq $hash) { $terminalFailure = $true; break }
        }
        if ($terminalFailure) { continue }
        # A file name is the pending identity. If Chrome replaced the same name
        # with different bytes, retry the new content under one pending record.
        $existing = $null
        foreach ($p in $pendingList) {
            if ([string]$p.name -eq $file.Name) { $existing = $p; break }
        }
        if ($existing) {
            if ([string]$existing.sha256 -ne $hash -or [long]$existing.bytes -ne [long]$file.Length) {
                $existing.sha256 = $hash
                $existing.bytes = [long]$file.Length
                $existing.attempts = 0
                $existing.nextAttemptAt = $null
                $existing.lastError = $null
            }
            continue
        }
        $id = [guid]::NewGuid().ToString('N')
        $pendingList.Add([pscustomobject][ordered]@{
            id = $id; name = $file.Name; sha256 = $hash; bytes = [long]$file.Length
            createdAt = (Get-Date).ToString('o'); attempts = 0
            nextAttemptAt = $null; lastError = $null; resultPath = $roundResultPath
        })
    }

    $readyPending = New-Object System.Collections.Generic.List[object]
    $waitingPending = New-Object System.Collections.Generic.List[object]
    $readyNames = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($p in $pendingList) {
        $wait = $false
        if ($p.nextAttemptAt) {
            $next = [DateTimeOffset]::MinValue
            if ([DateTimeOffset]::TryParse([string]$p.nextAttemptAt, [ref]$next) -and $next.LocalDateTime -gt $now) { $wait = $true }
        }
        if ($wait) { $waitingPending.Add($p) } else { $readyPending.Add($p); [void]$readyNames.Add([string]$p.name) }
    }
    $state.pending = @($pendingList.ToArray())
    if ($readyPending.Count -eq 0) {
        Save-BridgeState -StateDir $StateDir -State $state
        foreach ($priorPath in $priorResultCleanup) { try { [System.IO.File]::Delete($priorPath) } catch { } }
        return [pscustomobject]@{ Busy = $false; Candidates = $candidates.Count; Imported = 0; Failed = 0; Pending = $pendingList.Count; Receipts = @(); State = $state }
    }

    foreach ($p in $readyPending) {
        $p.resultPath = $roundResultPath
        $p.attempts = [int]$p.attempts + 1
        $p.nextAttemptAt = $null
    }
    $state.pending = @($pendingList.ToArray())
    Save-BridgeState -StateDir $StateDir -State $state
    $manifestLines = @($readyPending | ForEach-Object { [string]$_.name })
    [System.IO.File]::WriteAllText($roundManifestPath, ($manifestLines -join "`n") + "`n", (New-Object System.Text.UTF8Encoding($false)))

    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $output = ''
    $exitCode = 1
    try {
        $output = (& $ps -NoProfile -ExecutionPolicy Bypass -File $Importer -DumpDir $InboxDir -Archive $Archive -DoneDir $DoneDir -ResultPath $roundResultPath -ManifestPath $roundManifestPath 2>&1 | Out-String)
        $exitCode = $LASTEXITCODE
    } catch {
        $output = $_.Exception.Message
        $exitCode = 1
    }

    # Read the single round result once; every ready pending looks up its own
    # file entry in this object. Deleting it inside the loop broke batches.
    $roundResult = $null
    if ($exitCode -eq 0 -and [System.IO.File]::Exists($roundResultPath)) {
        try { $roundResult = [System.IO.File]::ReadAllText($roundResultPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json } catch { $roundResult = $null }
    }

    $successes = 0
    $failures = 0
    $errors = New-Object System.Collections.Generic.List[string]
    $newPending = New-Object System.Collections.Generic.List[object]
    foreach ($p in $waitingPending) {
        $newPending.Add($p)
        if ($p.lastError) { $errors.Add([string]$p.lastError) }
    }
    $roundReceipts = New-Object System.Collections.Generic.List[object]
    foreach ($p in $readyPending) {
        $fileResult = $null
        if ($roundResult) {
            foreach ($fr in @($roundResult.files)) {
                if ([string]$fr.name -eq [string]$p.name) { $fileResult = $fr; break }
            }
        }
        if ($exitCode -eq 0 -and $roundResult -and $fileResult -and ([string]$fileResult.status -eq 'imported')) {
            $invalid = [int]$fileResult.invalid
            $warning = if ($invalid -gt 0) { ([string]$invalid + ' invalid records were skipped; original export is preserved in archive destination') } else { '' }
            $receipt = [pscustomobject][ordered]@{
                id = [string]$p.id; name = [string]$p.name; status = 'imported'; sha256 = [string]$p.sha256
                bytes = [long]$p.bytes; createdAt = [string]$p.createdAt; completedAt = (Get-Date).ToString('o')
                views = [int]$fileResult.views; added = [int]$fileResult.added; invalid = $invalid
                destination = [string]$fileResult.destination
                message = $(if ($warning) { $warning } else { '' }); terminal = $false; warning = $warning
            }
            $arr = New-Object System.Collections.Generic.List[object]
            foreach ($r in @($state.receipts)) { if ($r) { $arr.Add($r) } }
            $arr.Add($receipt)
            Limit-BridgeReceipts -List $arr
            $state.receipts = @($arr.ToArray())
            $roundReceipts.Add($receipt)
            if ($warning) { $errors.Add($warning) }
            $successes++
        } elseif ($exitCode -eq 0 -and $roundResult -and $fileResult -and ([string]$fileResult.status -eq 'skipped')) {
            $reason = [string]$fileResult.reason
            $receipt = [pscustomobject][ordered]@{
                id = [string]$p.id; name = [string]$p.name; status = 'failed'; sha256 = [string]$p.sha256
                bytes = [long]$p.bytes; createdAt = [string]$p.createdAt; completedAt = (Get-Date).ToString('o')
                views = 0; added = 0; invalid = 0; destination = ''
                message = ('terminally skipped by importer: ' + $reason); terminal = $true; warning = ''
            }
            $arr = New-Object System.Collections.Generic.List[object]
            foreach ($r in @($state.receipts)) { if ($r) { $arr.Add($r) } }
            $arr.Add($receipt)
            Limit-BridgeReceipts -List $arr
            $state.receipts = @($arr.ToArray())
            $roundReceipts.Add($receipt)
            $errors.Add($receipt.message)
            $failures++
        } else {
            $msg = 'importer failed or returned no structured result'
            if ($output) { $trim = $output.Trim(); if ($trim.Length -gt 400) { $trim = $trim.Substring($trim.Length - 400) }; $msg = $trim }
            $p.lastError = $msg
            $failures++
            if ([int]$p.attempts -ge [Math]::Max(1, $MaxImportAttempts)) {
                $receipt = [pscustomobject][ordered]@{
                    id = [string]$p.id; name = [string]$p.name; status = 'failed'; sha256 = [string]$p.sha256
                    bytes = [long]$p.bytes; createdAt = [string]$p.createdAt; completedAt = (Get-Date).ToString('o')
                    views = $null; added = $null; invalid = $null; destination = ''
                    message = ('importer failed ' + [string]$p.attempts + ' times; source left in inbox: ' + $msg)
                    terminal = $true; warning = ''
                }
                $arr = New-Object System.Collections.Generic.List[object]
                foreach ($r in @($state.receipts)) { if ($r) { $arr.Add($r) } }
                $arr.Add($receipt)
                Limit-BridgeReceipts -List $arr
                $state.receipts = @($arr.ToArray())
                $roundReceipts.Add($receipt)
                $errors.Add($receipt.message)
            } else {
                $exp = [Math]::Min(8, [Math]::Max(0, [int]$p.attempts - 1))
                $delay = [Math]::Min([Math]::Max(1, $RetryMaxSeconds), [Math]::Max(1, $RetryBaseSeconds) * [Math]::Pow(2, $exp))
                $p.nextAttemptAt = $now.AddSeconds([int]$delay).ToString('o')
                $newPending.Add($p)
                $errors.Add($msg)
            }
        }
    }
    $state.pending = @($newPending.ToArray())
    $state.lastError = if ($errors.Count -gt 0) { $errors[$errors.Count - 1] } else { $null }
    Save-BridgeState -StateDir $StateDir -State $state
    foreach ($priorPath in $priorResultCleanup) { try { [System.IO.File]::Delete($priorPath) } catch { } }
    try { [System.IO.File]::Delete($roundManifestPath) } catch { }
    try { [System.IO.File]::Delete($roundResultPath) } catch { }
    return [pscustomobject]@{ Busy = $false; Candidates = $candidates.Count; Imported = $successes; Failed = $failures; Pending = $newPending.Count; Receipts = @($roundReceipts.ToArray()); State = $state }
}

$mutex = $null
$acquired = $false
try {
    $mutex = New-Object System.Threading.Mutex -ArgumentList @($false, $MutexName)
    try { $acquired = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) {
        $busyResult = [pscustomobject]@{ Busy = $true; Candidates = 0; Imported = 0; Failed = 0; Pending = 0; Receipts = @(); State = $null }
        if ($Json) { Write-Output ($busyResult | ConvertTo-Json -Depth 8) } else { Write-Output $busyResult }
        exit 0
    }
    if ($IntervalSeconds -lt 5) { $IntervalSeconds = 5 }
    $consecutiveFailures = 0
    do {
        if ($ParentPid -gt 0) {
            $parentAlive = $false
            try { $null = Get-Process -Id $ParentPid -ErrorAction Stop; $parentAlive = $true } catch { $parentAlive = $false }
            if (-not $parentAlive) { break }
        }
        $roundFailed = $false
        try {
            $roundResult = Invoke-BridgeRound -InboxDir $InboxDir -Archive $Archive -StateDir $StateDir -Importer $Importer -SettleSeconds $SettleSeconds -MaxImportAttempts $MaxImportAttempts -RetryBaseSeconds $RetryBaseSeconds -RetryMaxSeconds $RetryMaxSeconds
            $consecutiveFailures = 0
            $outResult = [pscustomobject]@{
                Busy = $false; Candidates = $roundResult.Candidates; Imported = $roundResult.Imported
                Failed = $roundResult.Failed; Pending = $roundResult.Pending; Receipts = $roundResult.Receipts
            }
            if ($Json) { Write-Output ($outResult | ConvertTo-Json -Depth 8) } else { Write-Output $outResult }
        } catch {
            $roundFailed = $true
            $consecutiveFailures++
            $fatalRoundError = $_.Exception.Message
            [Console]::Error.WriteLine(('archive-bridge round failed: ' + $fatalRoundError))
            if (-not $Watch) { throw }
            $factor = [Math]::Pow(2, [Math]::Min(5, $consecutiveFailures - 1))
            $sleepSeconds = [Math]::Min(300, [Math]::Max($IntervalSeconds, [int]($IntervalSeconds * $factor)))
            Start-Sleep -Seconds $sleepSeconds
            continue
        }
        if (-not $Watch) { break }
        Start-Sleep -Seconds $IntervalSeconds
    } while ($true)
} finally {
    if ($acquired -and $mutex) { try { $mutex.ReleaseMutex() } catch { } }
    if ($mutex) { $mutex.Dispose() }
}
