#requires -version 5.1
<#
  Contract + isolated integration tests for the read-only insights UI entry:
    settings-server.ps1  GET /api/preset?id=<whitelisted preset id>
    settings.html        nav entry "insights" + renderInsights()/loadInsight()
  Runs a private temp copy of the server on a random loopback port against a
  fixture DataRoot. Never touches the real archive, config.json or the tray.
#>
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $PSCommandPath
$proj = Split-Path -Parent $here

Describe 'settings read-only insights entry' {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('bili-insights-test-' + [guid]::NewGuid().ToString('N'))
    $root = Join-Path $tmp 'root'
    $data = Join-Path $tmp 'data'
    $srv = $null

    # ---- fixture -----------------------------------------------------------
    New-Item -ItemType Directory -Path (Join-Path $root 'lib') -Force | Out-Null
    New-Item -ItemType Directory -Path $data -Force | Out-Null
    $rvDir = Join-Path $data ([string]([char]0x5EF6 + [char]0x65F6 + [char]0x56DE + [char]0x770B))
    New-Item -ItemType Directory -Path $rvDir -Force | Out-Null
    $queuePath = Join-Path $rvDir 'queue.json'
    $queueText = '{"schema":"bili-revisit-queue/0.1","entries":[]}'
    [IO.File]::WriteAllText($queuePath, $queueText, (New-Object System.Text.UTF8Encoding($false)))
    New-Item -ItemType Directory -Path (Join-Path $root 'scripts\ui') -Force | Out-Null
    New-Item -ItemType Directory -Path (Join-Path $root 'scripts\ai') -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $proj 'scripts\settings-server.ps1') -Destination (Join-Path $root 'scripts\settings-server.ps1') -Force
    foreach ($f in 'settings.html', 'settings.schema.json') {
        Copy-Item -LiteralPath (Join-Path $proj ('scripts\ui\' + $f)) -Destination (Join-Path $root ('scripts\ui\' + $f)) -Force
    }
    Copy-Item -LiteralPath (Join-Path $proj 'scripts\ai\preset.ps1') -Destination (Join-Path $root 'scripts\ai\preset.ps1') -Force
    Copy-Item -Path (Join-Path $proj 'lib\*.ps1') -Destination (Join-Path $root 'lib') -Force
    $dirs = 'History', 'Fav', 'Cover', 'Profile', 'Log', 'Follow', 'Dms', 'Share', 'Download', 'Heat', 'Detail', 'HdCover', 'Dynamic', 'Export', 'Watch', 'WatchUp'
    $dobj = [ordered]@{}
    foreach ($d in $dirs) { $dobj[$d] = $d.ToLowerInvariant() }
    $cfg = [pscustomobject]@{ DataRoot = $data; Dirs = [pscustomobject]$dobj }
    [IO.File]::WriteAllText((Join-Path $root 'config.json'), ($cfg | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    $queueHashBefore = (Get-FileHash -LiteralPath $queuePath -Algorithm SHA256).Hash
    $filesBefore = @(Get-ChildItem -LiteralPath $data -Recurse -File | ForEach-Object { $_.FullName } | Sort-Object)

    $srv = Start-Process 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root 'scripts\settings-server.ps1'), '-Port', '0', '-NoBrowser', '-IdleMinutes', '2') -WindowStyle Hidden -PassThru
    $sf = Join-Path $root 'settings-server.json'
    for ($i = 0; $i -lt 80 -and -not (Test-Path -LiteralPath $sf); $i++) { Start-Sleep -Milliseconds 250 }
    $stateOk = Test-Path -LiteralPath $sf
    if ($stateOk) {
        $st = [IO.File]::ReadAllText($sf, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $base = 'http://127.0.0.1:' + $st.port
        $hdr = @{ 'X-Token' = [string]$st.token }
    }

    It 'parses and wires the insights page to the read-only endpoint' {
        $errs = $null
        $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $proj 'scripts\settings-server.ps1'), [ref]$null, [ref]$errs)
        @($errs).Count | Should Be 0
        $html = [IO.File]::ReadAllText((Join-Path $proj 'scripts\ui\settings.html'), [Text.Encoding]::UTF8)
        $html | Should Match 'data-sec="insights"'
        $html | Should Match "S\.section === 'insights'"
        $html | Should Match "api\('/api/preset\?id='"
        foreach ($id in 'fav-folder-audit', 'weekly-topics', 'up-profile', 'collection-audit', 'special-follow-seat', 'delayed-revisit') {
            $html | Should Match ("id: '" + $id + "'")
        }
        # The insights loader only talks to the read-only preset endpoint.
        $m = [regex]::Match($html, '(?s)async function loadInsight\(.*?\r?\n\}')
        $m.Success | Should Be $true
        $m.Value | Should Match '/api/preset'
        $m.Value | Should Not Match '/api/save|/api/apply|/api/tool|/api/folders'
    }

    It 'serves the page with the insights nav entry' {
        $stateOk | Should Be $true
        $ping = Invoke-WebRequest -UseBasicParsing -Uri ($base + '/ping') -TimeoutSec 10
        $ping.Content | Should Match 'bili-impression-settings'
        $page = Invoke-WebRequest -UseBasicParsing -Uri ($base + '/?t=' + $st.token) -TimeoutSec 15
        $page.Content | Should Match 'data-sec="insights"'
        $page.Content | Should Match ([string]([char]0x53EA + [char]0x8BFB + [char]0x9605 + [char]0x8BFB))
    }

    It 'rejects unknown ids, traversal attempts and missing tokens' {
        $stateOk | Should Be $true
        foreach ($bad in 'bogus', '..%2F..%2Fpreset', 'fav-folder-audit%20-OutFile%20x', '') {
            $code = 200
            try { Invoke-WebRequest -UseBasicParsing -Uri ($base + '/api/preset?id=' + $bad) -Headers $hdr -TimeoutSec 20 -ErrorAction Stop | Out-Null } catch { $code = [int]$_.Exception.Response.StatusCode }
            $code | Should Be 400
        }
        $code2 = 200
        try { Invoke-WebRequest -UseBasicParsing -Uri ($base + '/api/preset?id=delayed-revisit') -TimeoutSec 20 -ErrorAction Stop | Out-Null } catch { $code2 = [int]$_.Exception.Response.StatusCode }
        $code2 | Should Be 403
    }

    It 'returns the delayed-revisit envelope from the fixture DataRoot' {
        $stateOk | Should Be $true
        $r = Invoke-WebRequest -UseBasicParsing -Uri ($base + '/api/preset?id=delayed-revisit') -Headers $hdr -TimeoutSec 120
        $wrap = $r.Content | ConvertFrom-Json
        $wrap.ok | Should Be $true
        $wrap.id | Should Be 'delayed-revisit'
        [int]$wrap.exitCode | Should Be 0
        $d = $wrap.output | ConvertFrom-Json
        $d.schema | Should Be 'bili-preset/0.1'
        $d.preset | Should Be 'delayed-revisit'
        [int]$d.summary.total | Should Be 0
        @($d.items).Count | Should Be 0
    }

    It 'keeps the fixture DataRoot untouched and leaves no temp files' {
        $stateOk | Should Be $true
        (Get-FileHash -LiteralPath $queuePath -Algorithm SHA256).Hash | Should Be $queueHashBefore
        $filesAfter = @(Get-ChildItem -LiteralPath $data -Recurse -File | ForEach-Object { $_.FullName } | Sort-Object)
        ($filesAfter -join '|') | Should Be ($filesBefore -join '|')
        @(Get-ChildItem -LiteralPath $root -Filter '*.tmp' -ErrorAction SilentlyContinue).Count | Should Be 0
    }

    It 'stops the private server and removes the temp root' {
        if ($srv) {
            try { Stop-Process -Id $srv.Id -Force -ErrorAction Stop } catch { }
            try { [void]$srv.WaitForExit(8000) } catch { }
        }
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
        Test-Path -LiteralPath $tmp | Should Be $false
    }
}
