#requires -version 5.1
<#
  mcp\smoke.ps1 - end-to-end self test for mcp\server.ps1.

  Drives the server exactly like an MCP client: spawns it with redirected stdio,
  speaks JSON-RPC over the pipes, and checks the contract. It also snapshots the
  data root before and after, because the promise that matters most is "this
  server never writes into the archive".

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\mcp\smoke.ps1
    ... -SkipSelftest        (skip the selftest.ps1 regression step)

  Exit codes: 0 all passed, 1 one or more failed, 2 server would not start.

  This file is ASCII-only: a non-ASCII byte in a BOM-less .ps1 is read as GBK by
  Windows PowerShell 5.1 and breaks parsing. The Chinese test string is therefore
  built from code points.
#>
[CmdletBinding()]
param(
    [string]$Root = '',
    [switch]$SkipSelftest
)

$ErrorActionPreference = 'Stop'
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

if ($Root) { $Root = (Resolve-Path -LiteralPath $Root).Path }
else { $Root = Split-Path -Parent (Split-Path -Parent $PSCommandPath) }

. (Join-Path $Root 'lib\paths.ps1')
$ServerPath = Join-Path $Root 'mcp\server.ps1'
$QueryScript = Get-BiliScriptPath -Name 'query.ps1' -Root $Root
$SelftestPath = Get-BiliScriptPath -Name 'selftest.ps1' -Root $Root
$PsExe = 'powershell.exe'

$script:Pass = 0
$script:Fail = 0
$script:Failures = New-Object System.Collections.ArrayList
$script:Dead = $false
$script:Proc = $null

function Check {
    param([string]$Name, [bool]$Ok, [string]$Detail = '')
    if ($Ok) {
        $script:Pass++
        Write-Host ('  PASS  ' + $Name)
    }
    else {
        $script:Fail++
        if (-not $Detail) { $Detail = 'assertion failed' }
        [void]$script:Failures.Add($Name + ' :: ' + $Detail)
        Write-Host ('  FAIL  ' + $Name + '  [' + $Detail + ']')
    }
}

function Show-Failures {
    if ($script:Failures.Count -eq 0) { return }
    Write-Host ''
    Write-Host 'failures:'
    foreach ($f in $script:Failures) { Write-Host ('  - ' + $f) }
}

function Send-Raw {
    param([string]$Line)
    # .NET Framework has no ProcessStartInfo.StandardInputEncoding, and the
    # default pipe encoding is the OEM code page, which would mangle a Chinese
    # argument. Write UTF-8 bytes to the raw pipe instead - that is exactly what
    # a real MCP client does.
    $bytes = $script:Utf8.GetBytes($Line + "`n")
    $stream = $script:Proc.StandardInput.BaseStream
    $stream.Write($bytes, 0, $bytes.Length)
    $stream.Flush()
}

function Receive-Line {
    param([int]$TimeoutMs = 120000)
    try {
        $task = $script:Proc.StandardOutput.ReadLineAsync()
        if (-not $task.Wait($TimeoutMs)) {
            $script:Dead = $true
            Write-Host '  FAIL  server did not answer in ' + $TimeoutMs + ' ms'
            $script:Fail++
            [void]$script:Failures.Add('timeout waiting for a response')
            return $null
        }
        return $task.Result
    }
    catch {
        $script:Dead = $true
        return $null
    }
}

function Invoke-Call {
    param([int]$Id, [string]$Method, $Params)
    if ($script:Dead) { return $null }
    $msg = [ordered]@{ jsonrpc = '2.0'; id = $Id; method = $Method }
    if ($null -ne $Params) { $msg.params = $Params }
    Send-Raw ($msg | ConvertTo-Json -Depth 10 -Compress)
    $line = Receive-Line
    if ($null -eq $line) { return $null }
    try { return ($line | ConvertFrom-Json) }
    catch {
        Check ('response ' + $Id + ' is valid JSON') $false $line
        return $null
    }
}

function Invoke-Tool {
    param([int]$Id, [string]$Tool, $Arguments)
    $p = [ordered]@{ name = $Tool }
    if ($null -ne $Arguments) { $p.arguments = $Arguments }
    return (Invoke-Call -Id $Id -Method 'tools/call' -Params $p)
}

function Get-ToolText {
    param($Response)
    if ($null -eq $Response) { return $null }
    if ($null -eq $Response.result) { return $null }
    if ($null -eq $Response.result.content) { return $null }
    if ($Response.result.content.Count -lt 1) { return $null }
    return [string]$Response.result.content[0].text
}

function Convert-JsonText {
    # Any malformed or empty text becomes $null instead of a terminating error.
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try { return ($Text | ConvertFrom-Json) }
    catch { return $null }
}

function Get-Snapshot {
    param([string]$Dir)
    $rows = New-Object System.Collections.ArrayList
    foreach ($item in (Get-ChildItem -LiteralPath $Dir -Recurse -Depth 2 -Force -ErrorAction SilentlyContinue)) {
        $kind = 'F'
        $bytes = [string]$item.Length
        if ($item.PSIsContainer) { $kind = 'D'; $bytes = '' }
        [void]$rows.Add(($item.FullName + '|' + $kind + '|' + $bytes + '|' + [string]$item.LastWriteTimeUtc.Ticks))
    }
    return , ($rows.ToArray())
}

# ------------------------------------------------------------------ preflight
Write-Host '[1/11] preflight'
Check 'server.ps1 exists' (Test-Path -LiteralPath $ServerPath) $ServerPath
Check 'query.ps1 exists' (Test-Path -LiteralPath $QueryScript) $QueryScript
if (-not (Test-Path -LiteralPath $ServerPath)) { Show-Failures; exit 2 }

$cfgPath = Join-Path $Root 'config.json'
$DataRoot = ''
if (Test-Path -LiteralPath $cfgPath) {
    $cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($cfg.DataRoot) { $DataRoot = [string]$cfg.DataRoot }
}
Check 'config.json has a DataRoot' ($DataRoot -ne '') $cfgPath
if ($DataRoot -eq '') { Show-Failures; exit 2 }

$tmpReportsBefore = @(Get-ChildItem -LiteralPath $env:TEMP -Filter 'bili-mcp-report-*.md' -File -ErrorAction SilentlyContinue |
    ForEach-Object { $_.FullName })
$pwnPath = Join-Path $env:TEMP 'bili-mcp-pwn.json'
if (Test-Path -LiteralPath $pwnPath) { Remove-Item -LiteralPath $pwnPath -Force }

# --------------------------------------------------------------- snapshot before
Write-Host '[2/11] snapshot the data root (before)'
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$before = Get-Snapshot $DataRoot
$sw.Stop()
Write-Host ('  ' + $before.Count + ' entries, ' + $sw.ElapsedMilliseconds + ' ms')

# ------------------------------------------------------------------ start server
Write-Host '[3/11] start the server'
$psi = [System.Diagnostics.ProcessStartInfo]::new()
$psi.FileName = $PsExe
$psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $ServerPath + '"'
$psi.UseShellExecute = $false
$psi.CreateNoWindow = $true
$psi.WorkingDirectory = $Root
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = $script:Utf8
$psi.StandardErrorEncoding = $script:Utf8
try { $script:Proc = [System.Diagnostics.Process]::Start($psi) }
catch {
    Check 'server starts' $false $_.Exception.Message
    Show-Failures
    exit 2
}
Check 'server process started' ($null -ne $script:Proc)

# ------------------------------------------------------------------- handshake
Write-Host '[4/11] handshake'
$init = Invoke-Call -Id 1 -Method 'initialize' -Params ([ordered]@{
        protocolVersion = '2025-06-18'
        capabilities    = [ordered]@{}
        clientInfo      = [ordered]@{ name = 'smoke'; version = '0' }
    })
Check 'initialize answered' ($null -ne $init)
if ($init) {
    Check 'protocolVersion echoed' ([string]$init.result.protocolVersion -eq '2025-06-18') ([string]$init.result.protocolVersion)
    Check 'capabilities.tools declared' ($null -ne $init.result.capabilities.tools)
    Check 'serverInfo.name is bili-memory' ([string]$init.result.serverInfo.name -eq 'bili-memory') ([string]$init.result.serverInfo.name)
}

# notifications must not be answered: the next reply has to belong to ping.
Send-Raw '{"jsonrpc":"2.0","method":"notifications/initialized"}'
$ping = Invoke-Call -Id 2 -Method 'ping' -Params $null
Check 'notification produced no reply (ping was next)' ($null -ne $ping -and [int]$ping.id -eq 2)

# --------------------------------------------------------------- tool discovery
Write-Host '[5/11] tools/list'
$list = Invoke-Call -Id 3 -Method 'tools/list' -Params $null
Check 'tools/list answered' ($null -ne $list)
$toolNames = @()
if ($list -and $list.result) { $toolNames = @($list.result.tools | ForEach-Object { [string]$_.name }) }
Check 'three tools listed' ($toolNames.Count -eq 3) ($toolNames -join ',')
Check 'bili_query present' ($toolNames -contains 'bili_query')
Check 'bili_report present' ($toolNames -contains 'bili_report')
Check 'bili_content_stats present' ($toolNames -contains 'bili_content_stats')

$queryTool = $null
if ($list -and $list.result) { $queryTool = @($list.result.tools | Where-Object { $_.name -eq 'bili_query' })[0] }
if ($queryTool) {
    $schema = $queryTool.inputSchema
    Check 'bili_query schema is closed' ($schema.additionalProperties -eq $false)
    $srcSchema = $schema.properties.source
    Check 'source default is both' ([string]$srcSchema.default -eq 'both') ([string]$srcSchema.default)
    Check 'limit is capped at 200' ([int]$schema.properties.limit.maximum -eq 200) ([string]$schema.properties.limit.maximum)
    Check 'limit floor is 1' ([int]$schema.properties.limit.minimum -eq 1) ([string]$schema.properties.limit.minimum)
}
else { Check 'bili_query schema readable' $false }

# ------------------------------------------------------------------ query paths
Write-Host '[6/11] query baselines'
$q1 = Invoke-Tool -Id 4 -Tool 'bili_query' -Arguments ([ordered]@{ source = 'both'; limit = 3 })
$envl = $null
if ($q1) { $envl = Convert-JsonText (Get-ToolText $q1) }
if ($q1) {
    Check 'query is not an error' ($q1.result.isError -eq $false) (Get-ToolText $q1)
    Check 'envelope schema is 1' ([int]$envl.schema -eq 1) ([string]$envl.schema)
    Check 'returned matches limit' ([int]$envl.returned -eq 3) ([string]$envl.returned)
    Check 'matched is larger than returned' ([int]$envl.matched -gt 3) ([string]$envl.matched)
    Check 'query.source echoed as both' ([string]$envl.query.source -eq 'both') ([string]$envl.query.source)
    Check 'items carry bvid/title/time' ([bool]($envl.items[0].bvid) -and [bool]($envl.items[0].title) -and ($null -ne $envl.items[0].time))
}

$firstBvid = ''
$firstSource = 'history'
if ($envl -and $envl.items.Count -gt 0) {
    $firstBvid = [string]$envl.items[0].bvid
    $firstSource = [string]$envl.items[0].source
}
$q2 = Invoke-Tool -Id 5 -Tool 'bili_query' -Arguments ([ordered]@{ bvid = $firstBvid; source = $firstSource; limit = 10 })
$envl2 = $null
if ($q2) { $envl2 = Convert-JsonText (Get-ToolText $q2) }
# The same bvid can legitimately appear more than once (watched on several days),
# so the filter proves itself by returning only that bvid - not by returning one row.
$bvidAllMatch = $false
if ($envl2 -and $envl2.items.Count -gt 0) {
    $bvidAllMatch = $true
    foreach ($it in @($envl2.items)) {
        if ([string]$it.bvid -ne $firstBvid) { $bvidAllMatch = $false }
    }
}
Check 'bvid filter returns rows' ($q2 -and [int]$envl2.returned -ge 1) $(if ($envl2) { [string]$envl2.returned } else { 'no response' })
Check 'bvid filter returns only that bvid' $bvidAllMatch
Check 'bvid filter echoes the id' ($envl2 -and [string]$envl2.query.bvid -eq $firstBvid) $(if ($envl2) { [string]$envl2.query.bvid } else { 'no response' })

# ------------------------------------------------------------- encoding + text
Write-Host '[7/11] encoding and quoting'
$cn = ([char]0x4E2D).ToString() + ([char]0x6587).ToString()
$q3 = Invoke-Tool -Id 6 -Tool 'bili_query' -Arguments ([ordered]@{ text = $cn; source = 'history'; limit = 5 })
$envl3 = $null
if ($q3) { $envl3 = Convert-JsonText (Get-ToolText $q3) }
Check 'non-ASCII argument survives the pipe' ($q3 -and $q3.result.isError -eq $false -and [string]$envl3.query.text -eq $cn) $(if ($envl3) { [string]$envl3.query.text } else { 'no response' })

$q4 = Invoke-Tool -Id 7 -Tool 'bili_query' -Arguments ([ordered]@{ text = 'AI'; source = 'history'; limit = 5 })
$envl4 = $null
if ($q4) { $envl4 = Convert-JsonText (Get-ToolText $q4) }
Check 'text search echoes its term' ($q4 -and $q4.result.isError -eq $false -and [string]$envl4.query.text -eq 'AI')

# A value that tries to smuggle a write argument must arrive as one literal string.
$evil = 'x" -OutFile "' + $pwnPath + '" "'
$q5 = Invoke-Tool -Id 8 -Tool 'bili_query' -Arguments ([ordered]@{ up = $evil; source = 'history'; limit = 1 })
$envl5 = $null
if ($q5) { $envl5 = Convert-JsonText (Get-ToolText $q5) }
Check 'quoted argument stays a single value' ($q5 -and [string]$envl5.query.up -eq $evil) $(if ($envl5) { [string]$envl5.query.up } else { 'no response' })
Check 'no injected -OutFile was honoured' (-not (Test-Path -LiteralPath $pwnPath)) $pwnPath

$q6 = Invoke-Tool -Id 9 -Tool 'bili_query' -Arguments ([ordered]@{ up = 'C:\temp\'; source = 'history'; limit = 1 })
$envl6 = $null
if ($q6) { $envl6 = Convert-JsonText (Get-ToolText $q6) }
Check 'trailing backslash survives quoting' ($q6 -and [string]$envl6.query.up -eq 'C:\temp\') $(if ($envl6) { [string]$envl6.query.up } else { 'no response' })

# ------------------------------------------------------------------- error paths
Write-Host '[8/11] error contract'
$e1 = Invoke-Tool -Id 10 -Tool 'bili_query' -Arguments ([ordered]@{ limit = 0 })
Check 'limit=0 is rejected with -32602' ($e1 -and [int]$e1.error.code -eq -32602) $(if ($e1 -and $e1.error) { [string]$e1.error.code } else { 'no error object' })
$e2 = Invoke-Tool -Id 11 -Tool 'bili_query' -Arguments ([ordered]@{ limit = 500 })
Check 'limit=500 is rejected with -32602' ($e2 -and [int]$e2.error.code -eq -32602)
$e3 = Invoke-Tool -Id 12 -Tool 'bili_query' -Arguments ([ordered]@{ sort = 'nope' })
Check 'unknown sort is rejected with -32602' ($e3 -and [int]$e3.error.code -eq -32602)
$e4 = Invoke-Tool -Id 13 -Tool 'bili_query' -Arguments ([ordered]@{ nosuch = 1 })
Check 'unknown argument is rejected with -32602' ($e4 -and [int]$e4.error.code -eq -32602)
$e5 = Invoke-Tool -Id 14 -Tool 'bili_nope' -Arguments $null
Check 'unknown tool is rejected with -32602' ($e5 -and [int]$e5.error.code -eq -32602)
$e6 = Invoke-Call -Id 15 -Method 'no/such/method' -Params $null
Check 'unknown method is rejected with -32601' ($e6 -and [int]$e6.error.code -eq -32601)
Send-Raw '{not json'
$e7raw = Receive-Line
$e7 = $null
if ($e7raw) { $e7 = Convert-JsonText $e7raw }
Check 'bad JSON is rejected with -32700' ($e7 -and [int]$e7.error.code -eq -32700 -and $null -eq $e7.id)

$e8 = Invoke-Tool -Id 16 -Tool 'bili_query' -Arguments ([ordered]@{ from = '2026-13-99' })
$e8text = ''
if ($e8) { $e8text = Get-ToolText $e8 }
Check 'bad date is a tool error, not a crash' ($e8 -and $e8.result.isError -eq $true) $e8text
Check 'bad date explains itself' ($e8text -like '*cannot parse -From*') $e8text

# --------------------------------------------------------------- content stats
$c1 = Invoke-Tool -Id 17 -Tool 'bili_content_stats' -Arguments $null
$c1env = $null
if ($c1) { $c1env = Convert-JsonText (Get-ToolText $c1) }
Check 'content_stats returns the envelope' ($c1 -and $c1.result.isError -eq $false -and [int]$c1env.schema -eq 1)
Check 'content_stats reports a level' ($c1env -and [string]$c1env.level -ne '') ([string]$c1env.level)

# ---------------------------------------------------------------------- report
Write-Host '[9/11] report'
$r1 = Invoke-Tool -Id 18 -Tool 'bili_report' -Arguments ([ordered]@{ format = 'both' })
$rtext = ''
if ($r1) { $rtext = Get-ToolText $r1 }
$robj = $null
try { $robj = Convert-JsonText $rtext } catch { }
Check 'report is not an error' ($r1 -and $r1.result.isError -eq $false) $rtext
Check 'report has summary and markdown' ($robj -and $null -ne $robj.summary -and [string]$robj.markdown -ne '')
if ($robj) {
    Check 'summary counts history rows' ([int]$robj.summary.history_rows -gt 1000) ([string]$robj.summary.history_rows)
    Check 'summary counts favourites' ([int]$robj.summary.favorite_rows -gt 10000) ([string]$robj.summary.favorite_rows)
    Check 'summary reports watched hours' ([double]$robj.summary.watched_hours -gt 0) ([string]$robj.summary.watched_hours)
    $mdText = [string]$robj.markdown
    $mdHead = $mdText
    if ($mdHead.Length -gt 20) { $mdHead = $mdHead.Substring(0, 20) }
    $mdHead = $mdHead.Replace("`n", ' ')
    Check 'markdown looks like the report' ($mdText -like '# *') $mdHead
}

$r2 = Invoke-Tool -Id 19 -Tool 'bili_report' -Arguments ([ordered]@{ format = 'summary'; top_n = 5 })
$r2text = ''
if ($r2) { $r2text = Get-ToolText $r2 }
$r2obj = $null
try { $r2obj = Convert-JsonText $r2text } catch { }
Check 'summary format returns bare JSON' ($r2obj -and [int]$r2obj.schema -eq 1)

$tmpReportsAfter = @(Get-ChildItem -LiteralPath $env:TEMP -Filter 'bili-mcp-report-*.md' -File -ErrorAction SilentlyContinue |
    ForEach-Object { $_.FullName })
$leftovers = @($tmpReportsAfter | Where-Object { $tmpReportsBefore -notcontains $_ })
Check 'no temporary report file left behind' ($leftovers.Count -eq 0) ($leftovers -join '; ')

# -------------------------------------------------------------- snapshot after
# The comparison has to happen before the selftest step: selftest.ps1 calls
# "report.ps1 -Json" without -OutFile, so report.ps1 writes a markdown file into
# <DataRoot>\<Report.Dir> on every selftest run. That predates this server and is
# excluded here on purpose - the claim being tested is that the MCP server itself
# writes nothing, not that selftest is silent.
Write-Host '[10/11] snapshot the data root (after the MCP calls)'
$after = Get-Snapshot $DataRoot
$diff = @(Compare-Object -ReferenceObject $before -DifferenceObject $after)
Check 'MCP calls left the data root untouched' ($diff.Count -eq 0) ($diff.Count.ToString() + ' changed entries')
if ($diff.Count -gt 0) {
    foreach ($d in ($diff | Select-Object -First 8)) { Write-Host ('    ' + $d.SideIndicator + ' ' + $d.InputObject) }
}

# -------------------------------------------------------------- selftest + close
if (-not $SkipSelftest -and (Test-Path -LiteralPath $SelftestPath)) {
    Write-Host '[11/11] selftest.ps1 regression'
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $stOut = & $PsExe -NoProfile -ExecutionPolicy Bypass -File $SelftestPath 2>&1
    $stCode = $LASTEXITCODE
    $sw2.Stop()
    $stDetail = 'exit ' + $stCode + ' after ' + $sw2.ElapsedMilliseconds + ' ms'
    if ($stCode -ne 0) { $stDetail = $stDetail + ' :: ' + (($stOut | Select-Object -Last 3) -join ' / ') }
    Check 'selftest still passes' ($stCode -eq 0) $stDetail

    $afterSelftest = Get-Snapshot $DataRoot
    $extra = @(Compare-Object -ReferenceObject $after -DifferenceObject $afterSelftest)
    if ($extra.Count -gt 0) {
        Write-Host ('  note: selftest.ps1 itself added ' + $extra.Count + ' entr(y|ies) under the data root (pre-existing, not the MCP server):')
        foreach ($x in ($extra | Select-Object -First 5)) { Write-Host ('    ' + $x.SideIndicator + ' ' + $x.InputObject) }
    }
}

try { $script:Proc.StandardInput.Close() } catch { }
$exited = $false
try { $exited = $script:Proc.WaitForExit(15000) } catch { }
if (-not $exited) { try { $script:Proc.Kill() } catch { } }
Check 'server exits cleanly on stdin EOF' ($exited -and $script:Proc.ExitCode -eq 0) $(if ($exited) { 'exit ' + $script:Proc.ExitCode } else { 'had to be killed' })

$stderrText = ''
try { $stderrText = $script:Proc.StandardError.ReadToEnd() } catch { }
if ($stderrText.Trim()) {
    Write-Host '  server stderr:'
    foreach ($l in ($stderrText.Trim() -split "`r?`n")) { Write-Host ('    ' + $l) }
}

Write-Host ''
if ($script:Fail -eq 0) {
    Write-Host ('OK: ' + $script:Pass + ' checks passed, data root untouched.')
    exit 0
}
Write-Host ('FAILED: ' + $script:Fail + ' of ' + ($script:Pass + $script:Fail) + ' checks failed.')
Show-Failures
exit 1
