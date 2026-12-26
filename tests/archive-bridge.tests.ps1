#requires -version 5.1
# End-to-end temp-archive tests for the extension export -> tray-side file bridge.
# No real Downloads or real archive is touched. ASCII-only for Windows PowerShell 5.1.

$bridgeRoot = Split-Path -Parent $PSScriptRoot
$bridgeScript = Join-Path $bridgeRoot 'tools\archive-bridge.ps1'
$bridgeImporter = Join-Path $bridgeRoot 'tools\bridge\import-export.ps1'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:testMutexName = 'Local\BiliBridgeTest_' + [guid]::NewGuid().ToString('N')

function ConvertFrom-CodePoints {
    param([int[]]$CodePoints)
    return (-join ($CodePoints | ForEach-Object { [char]$_ }))
}

function New-BridgeFixture {
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('bili-bridge-test-' + [guid]::NewGuid().ToString('N'))
    $inbox = Join-Path $root 'inbox'
    $archive = Join-Path $root 'archive'
    $state = Join-Path $root 'state'
    $watch = Join-Path $archive (ConvertFrom-CodePoints @(0x89C2,0x770B,0x8BB0,0x5F55))
    $done = Join-Path $archive (ConvertFrom-CodePoints @(0x5BFC,0x51FA,0x5C,0x5DF2,0x5BFC,0x5165))
    foreach ($d in @($root, $inbox, $archive, $state, $watch, $done)) { [void][System.IO.Directory]::CreateDirectory($d) }
    return [pscustomobject]@{ Root = $root; Inbox = $inbox; Archive = $archive; State = $state; Watch = $watch; Done = $done }
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}

function New-BridgeDump {
    param([long]$BaseMs = (1766200000 * 1000))
    $views = @(
        [ordered]@{ at = $BaseMs; bvid = 'BVold'; title = 'old duplicate'; author = 'a'; authorMid = 1; tag = ''; duration = 100; progress = 50; isFinish = 0; videos = 1; business = ''; oid = $null },
        [ordered]@{ at = ($BaseMs + 5000); bvid = 'BVnew'; title = 'new view'; author = 'b'; authorMid = 2; tag = 't'; duration = 200; progress = 200; isFinish = 1; videos = 1; business = ''; oid = $null }
    )
    return ([ordered]@{ app = 'bili-impression'; version = 1; mode = 'incremental'; exportedAt = '2026-12-20T08:00:00.000Z'; counts = @{ views = $views.Count }; views = $views } | ConvertTo-Json -Depth 8)
}

function Invoke-BridgeProcess {
    param($Fixture, [int]$SettleSeconds = 0, [string[]]$ExtraArgs = @(), [switch]$NoImporter)
    $argsList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $bridgeScript, '-InboxDir', $Fixture.Inbox, '-Archive', $Fixture.Archive, '-StateDir', $Fixture.State)
    if (-not $NoImporter) { $argsList += @('-Importer', $bridgeImporter) }
    $argsList += @('-SettleSeconds', ([string]$SettleSeconds), '-MutexName', $script:testMutexName, '-Json') + $ExtraArgs
    $out = & $psExe @argsList 2>&1
    $exit = $LASTEXITCODE
    $text = ($out | Out-String).Trim()
    $obj = $null
    if ($text) { try { $obj = $text | ConvertFrom-Json } catch { $obj = $null } }
    return [pscustomobject]@{ Exit = $exit; Text = $text; Result = $obj }
}

Describe 'archive bridge end to end' {
    It 'imports a settled incremental export, dedupes, moves it and writes one durable receipt' {
        $fx = New-BridgeFixture
        try {
            $base = [long](1766200000 * 1000)
            $month = [DateTimeOffset]::FromUnixTimeMilliseconds($base).ToString('yyyy-MM')
            $monthFile = Join-Path $fx.Watch ($month + '.jsonl')
            $existing = ([ordered]@{ view_at = [long][math]::Floor($base / 1000); bvid = 'BVold'; title = 'already there' } | ConvertTo-Json -Compress)
            Write-Utf8NoBom -Path $monthFile -Text ($existing + "`n")
            $name = 'bili-impression-inc-20261220-080000.json'
            Write-Utf8NoBom -Path (Join-Path $fx.Inbox $name) -Text (New-BridgeDump -BaseMs $base)
            Write-Utf8NoBom -Path (Join-Path $fx.Inbox 'bili-impression-log-20261220-080001.json') -Text '{"kind":"log"}'
            $old = (Get-Date).AddMinutes(-5)
            (Get-Item -LiteralPath (Join-Path $fx.Inbox $name)).LastWriteTime = $old
            (Get-Item -LiteralPath (Join-Path $fx.Inbox 'bili-impression-log-20261220-080001.json')).LastWriteTime = $old

            $r = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0 -NoImporter
            $r.Exit | Should Be 0
            $r.Result | Should Not BeNullOrEmpty
            [int]$r.Result.Imported | Should Be 1
            [int]$r.Result.Failed | Should Be 0
            [int]$r.Result.Pending | Should Be 0
            @($r.Result.Receipts).Count | Should Be 1
            $receipt = @($r.Result.Receipts)[0]
            [string]$receipt.status | Should Be 'imported'
            [int]$receipt.views | Should Be 2
            [int]$receipt.added | Should Be 1
            [int]$receipt.invalid | Should Be 0
            (Test-Path -LiteralPath (Join-Path $fx.Inbox $name)) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $fx.Inbox 'bili-impression-log-20261220-080001.json')) | Should Be $true
            $receipt.destination | Should Not BeNullOrEmpty
            (Test-Path -LiteralPath ([string]$receipt.destination)) | Should Be $true
            (([System.IO.Path]::GetDirectoryName([string]$receipt.destination)) -eq $fx.Done) | Should Be $true
            @([System.IO.File]::ReadAllLines($monthFile)).Count | Should Be 2
            $state = [System.IO.File]::ReadAllText((Join-Path $fx.State 'bridge-state.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            @($state.receipts).Count | Should Be 1
            @($state.pending).Count | Should Be 0

            $again = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0
            $again.Exit | Should Be 0
            [int]$again.Result.Candidates | Should Be 0
            [int]$again.Result.Imported | Should Be 0
            @($again.Result.Receipts).Count | Should Be 0
            $state2 = [System.IO.File]::ReadAllText((Join-Path $fx.State 'bridge-state.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            @($state2.receipts).Count | Should Be 1
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'does not touch an export newer than the settle window' {
        $fx = New-BridgeFixture
        try {
            $path = Join-Path $fx.Inbox 'bili-impression-inc-20261220-080100.json'
            Write-Utf8NoBom -Path $path -Text (New-BridgeDump)
            $r = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 60
            $r.Exit | Should Be 0
            [int]$r.Result.Candidates | Should Be 0
            [int]$r.Result.Imported | Should Be 0
            (Test-Path -LiteralPath $path) | Should Be $true
            @([System.IO.Directory]::GetFiles($fx.Watch)).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'records a terminal failed receipt for invalid JSON and does not retry it forever' {
        $fx = New-BridgeFixture
        try {
            $path = Join-Path $fx.Inbox 'bili-impression-inc-20261220-080200.json'
            Write-Utf8NoBom -Path $path -Text '{ not valid json'
            $r = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0
            $r.Exit | Should Be 0
            [int]$r.Result.Imported | Should Be 0
            [int]$r.Result.Failed | Should Be 1
            [int]$r.Result.Pending | Should Be 0
            $receipt = @($r.Result.Receipts)[0]
            [string]$receipt.status | Should Be 'failed'
            $receipt.terminal | Should Be $true
            [string]$receipt.message | Should Match 'invalid-json'
            (Test-Path -LiteralPath $path) | Should Be $true
            $again = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0
            $again.Exit | Should Be 0
            [int]$again.Result.Imported | Should Be 0
            [int]$again.Result.Failed | Should Be 0
            [int]$again.Result.Pending | Should Be 0
            @($again.Result.Receipts).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'reconciles a crash-window pending intent from the archive destination' {
        $fx = New-BridgeFixture
        try {
            $name = 'bili-impression-inc-20261220-080300.json'
            Write-Utf8NoBom -Path (Join-Path $fx.Done $name) -Text (New-BridgeDump)
            $pending = [ordered]@{
                schemaVersion = 1; updatedAt = $null; lastError = $null
                pending = @([ordered]@{ id = 'prior-id'; name = $name; sha256 = 'abc'; bytes = 123; createdAt = '2026-12-20T08:00:00.0000000+08:00'; attempts = 1; resultPath = (Join-Path $fx.State 'pending\gone.json') })
                receipts = @()
            }
            Write-Utf8NoBom -Path (Join-Path $fx.State 'bridge-state.json') -Text ($pending | ConvertTo-Json -Depth 8)
            $r = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0
            $r.Exit | Should Be 0
            $state = [System.IO.File]::ReadAllText((Join-Path $fx.State 'bridge-state.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            @($state.pending).Count | Should Be 0
            @($state.receipts).Count | Should Be 1
            [string]$state.receipts[0].status | Should Be 'reconciled'
            [string]$state.receipts[0].destination | Should Be (Join-Path $fx.Done $name)
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'recovers the receipt from a completed structured result after a bridge crash' {
        $fx = New-BridgeFixture
        try {
            $name = 'bili-impression-inc-20261220-080400.json'
            $resultPath = Join-Path $fx.State 'pending\old-result.json'
            [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $resultPath))
            $dest = Join-Path $fx.Done $name
            Write-Utf8NoBom -Path $dest -Text '{}'
            $result = [ordered]@{ ok = $true; files = @([ordered]@{ name = $name; status = 'imported'; views = 3; added = 2; invalid = 0; destination = $dest }) }
            Write-Utf8NoBom -Path $resultPath -Text ($result | ConvertTo-Json -Depth 6)
            $pending = [ordered]@{
                schemaVersion = 1; updatedAt = $null; lastError = $null
                pending = @([ordered]@{ id = 'prior-result-id'; name = $name; sha256 = 'def'; bytes = 456; createdAt = '2026-12-20T08:00:00.0000000+08:00'; attempts = 1; resultPath = $resultPath })
                receipts = @()
            }
            Write-Utf8NoBom -Path (Join-Path $fx.State 'bridge-state.json') -Text ($pending | ConvertTo-Json -Depth 8)
            $r = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0
            $r.Exit | Should Be 0
            $state = [System.IO.File]::ReadAllText((Join-Path $fx.State 'bridge-state.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            @($state.pending).Count | Should Be 0
            @($state.receipts).Count | Should Be 1
            [string]$state.receipts[0].status | Should Be 'imported'
            [int]$state.receipts[0].added | Should Be 2
            [string]$state.receipts[0].message | Should Match 'completed importer result'
            (Test-Path -LiteralPath $resultPath) | Should Be $false
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'recovers full receipts for every file in a crashed multi-file batch' {
        $fx = New-BridgeFixture
        try {
            $name1 = 'bili-impression-inc-20261220-080450.json'
            $name2 = 'bili-impression-inc-20261220-080451.json'
            $resultPath = Join-Path $fx.State 'pending\old-batch-result.json'
            [void][System.IO.Directory]::CreateDirectory((Split-Path -Parent $resultPath))
            $dest1 = Join-Path $fx.Done $name1
            $dest2 = Join-Path $fx.Done $name2
            Write-Utf8NoBom -Path $dest1 -Text '{}'
            Write-Utf8NoBom -Path $dest2 -Text '{}'
            $result = [ordered]@{ ok = $true; files = @(
                [ordered]@{ name = $name1; status = 'imported'; views = 2; added = 1; invalid = 0; destination = $dest1 },
                [ordered]@{ name = $name2; status = 'imported'; views = 5; added = 3; invalid = 1; destination = $dest2 }
            ) }
            Write-Utf8NoBom -Path $resultPath -Text ($result | ConvertTo-Json -Depth 6)
            $pending = [ordered]@{
                schemaVersion = 1; updatedAt = $null; lastError = $null
                pending = @(
                    [ordered]@{ id = 'batch-1'; name = $name1; sha256 = 'aaa'; bytes = 100; createdAt = '2026-12-20T08:00:00.0000000+08:00'; attempts = 1; resultPath = $resultPath },
                    [ordered]@{ id = 'batch-2'; name = $name2; sha256 = 'bbb'; bytes = 200; createdAt = '2026-12-20T08:00:01.0000000+08:00'; attempts = 1; resultPath = $resultPath }
                )
                receipts = @()
            }
            Write-Utf8NoBom -Path (Join-Path $fx.State 'bridge-state.json') -Text ($pending | ConvertTo-Json -Depth 8)
            $r = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0
            $r.Exit | Should Be 0
            $state = [System.IO.File]::ReadAllText((Join-Path $fx.State 'bridge-state.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            @($state.pending).Count | Should Be 0
            @($state.receipts).Count | Should Be 2
            $byName = @{}
            foreach ($receipt in @($state.receipts)) { $byName[[string]$receipt.name] = $receipt }
            [string]$byName[$name1].status | Should Be 'imported'
            [int]$byName[$name1].views | Should Be 2
            [int]$byName[$name1].added | Should Be 1
            [string]$byName[$name2].status | Should Be 'imported'
            [int]$byName[$name2].views | Should Be 5
            [int]$byName[$name2].added | Should Be 3
            [string]$byName[$name2].warning | Should Match '1 invalid'
            (Test-Path -LiteralPath $resultPath) | Should Be $false
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'quarantines a corrupt bridge ledger and continues from a fresh ledger' {
        $fx = New-BridgeFixture
        try {
            $path = Join-Path $fx.State 'bridge-state.json'
            Write-Utf8NoBom -Path $path -Text '{ broken ledger'
            $r = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0
            $r.Exit | Should Be 0
            @(Get-ChildItem -LiteralPath $fx.State -Filter 'bridge-state.json.corrupt-*' -File).Count | Should Be 1
            $state = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [int]$state.schemaVersion | Should Be 1
            @($state.pending).Count | Should Be 0
            @($state.receipts).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'imports a multi-file batch and gives every file its own receipt' {
        $fx = New-BridgeFixture
        try {
            $base = [long](1766200000 * 1000)
            $month = [DateTimeOffset]::FromUnixTimeMilliseconds($base).ToString('yyyy-MM')
            $monthFile = Join-Path $fx.Watch ($month + '.jsonl')
            $existing = ([ordered]@{ view_at = [long][math]::Floor($base / 1000); bvid = 'BVold'; title = 'already there' } | ConvertTo-Json -Compress)
            Write-Utf8NoBom -Path $monthFile -Text ($existing + "`n")
            $name1 = 'bili-impression-inc-20261220-080500.json'
            $name2 = 'bili-impression-inc-20261220-080501.json'
            Write-Utf8NoBom -Path (Join-Path $fx.Inbox $name1) -Text (New-BridgeDump -BaseMs $base)
            Write-Utf8NoBom -Path (Join-Path $fx.Inbox $name2) -Text ((New-BridgeDump -BaseMs $base).Replace('BVnew', 'BVnew2'))
            $r = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0
            $r.Exit | Should Be 0
            $r.Result | Should Not BeNullOrEmpty
            [int]$r.Result.Candidates | Should Be 2
            [int]$r.Result.Imported | Should Be 2
            [int]$r.Result.Failed | Should Be 0
            [int]$r.Result.Pending | Should Be 0
            $receipts = @($r.Result.Receipts)
            $receipts.Count | Should Be 2
            [int]$receipts[0].added | Should Be 1
            [int]$receipts[1].added | Should Be 1
            @($receipts | Where-Object { [string]$_.status -eq 'imported' }).Count | Should Be 2
            @([System.IO.File]::ReadAllLines($monthFile)).Count | Should Be 3
            (Test-Path -LiteralPath (Join-Path $fx.Inbox $name1)) | Should Be $false
            (Test-Path -LiteralPath (Join-Path $fx.Inbox $name2)) | Should Be $false
            $state = [System.IO.File]::ReadAllText((Join-Path $fx.State 'bridge-state.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            @($state.pending).Count | Should Be 0
            @($state.receipts).Count | Should Be 2
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'backs off persistent importer failures and terminates at the configured attempt cap' {
        $fx = New-BridgeFixture
        try {
            $name = 'bili-impression-inc-20261220-080600.json'
            $inboxFile = Join-Path $fx.Inbox $name
            Write-Utf8NoBom -Path $inboxFile -Text (New-BridgeDump)
            Remove-Item -LiteralPath $fx.Watch -Recurse -Force
            $extra = @('-MaxImportAttempts', '2', '-RetryBaseSeconds', '60')
            $first = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0 -ExtraArgs $extra
            $first.Exit | Should Be 0
            [int]$first.Result.Imported | Should Be 0
            [int]$first.Result.Failed | Should Be 1
            [int]$first.Result.Pending | Should Be 1
            @($first.Result.Receipts).Count | Should Be 0
            $statePath = Join-Path $fx.State 'bridge-state.json'
            $state = [System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [int]$state.pending[0].attempts | Should Be 1
            $state.pending[0].nextAttemptAt | Should Not BeNullOrEmpty
            $second = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0 -ExtraArgs $extra
            $second.Exit | Should Be 0
            [int]$second.Result.Failed | Should Be 0
            [int]$second.Result.Pending | Should Be 1
            $state = [System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            [int]$state.pending[0].attempts | Should Be 1
            $state.pending[0].nextAttemptAt = (Get-Date).AddSeconds(-1).ToString('o')
            Write-Utf8NoBom -Path $statePath -Text ($state | ConvertTo-Json -Depth 10)
            $third = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0 -ExtraArgs $extra
            $third.Exit | Should Be 0
            [int]$third.Result.Imported | Should Be 0
            [int]$third.Result.Failed | Should Be 1
            [int]$third.Result.Pending | Should Be 0
            $failedReceipt = @($third.Result.Receipts)[0]
            [string]$failedReceipt.status | Should Be 'failed'
            $failedReceipt.terminal | Should Be $true
            [string]$failedReceipt.message | Should Match 'importer failed 2 times'
            (Test-Path -LiteralPath $inboxFile) | Should Be $true
            $fourth = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0 -ExtraArgs $extra
            $fourth.Exit | Should Be 0
            [int]$fourth.Result.Failed | Should Be 0
            [int]$fourth.Result.Pending | Should Be 0
            @($fourth.Result.Receipts).Count | Should Be 0
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }

    It 'replaces a same-name pending record when the rewritten file has a new hash' {
        $fx = New-BridgeFixture
        try {
            $name = 'bili-impression-inc-20261220-080700.json'
            $inboxFile = Join-Path $fx.Inbox $name
            Write-Utf8NoBom -Path $inboxFile -Text (New-BridgeDump)
            Remove-Item -LiteralPath $fx.Watch -Recurse -Force
            $extra = @('-MaxImportAttempts', '3', '-RetryBaseSeconds', '60')
            $first = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0 -ExtraArgs $extra
            [int]$first.Result.Pending | Should Be 1
            $statePath = Join-Path $fx.State 'bridge-state.json'
            $state = [System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
            $oldHash = [string]$state.pending[0].sha256
            [void][System.IO.Directory]::CreateDirectory($fx.Watch)
            $rewritten = (New-BridgeDump).Replace('BVnew', 'BVnew2') + "`n"
            Write-Utf8NoBom -Path $inboxFile -Text $rewritten
            $newHash = (Get-FileHash -LiteralPath $inboxFile -Algorithm SHA256).Hash.ToLowerInvariant()
            $newHash | Should Not Be $oldHash
            $second = Invoke-BridgeProcess -Fixture $fx -SettleSeconds 0 -ExtraArgs $extra
            $second.Exit | Should Be 0
            [int]$second.Result.Imported | Should Be 1
            [int]$second.Result.Failed | Should Be 0
            [int]$second.Result.Pending | Should Be 0
            $receipt = @($second.Result.Receipts)[0]
            [string]$receipt.sha256 | Should Be $newHash
            [int]$receipt.added | Should Be 2
        } finally { Remove-Item -LiteralPath $fx.Root -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
