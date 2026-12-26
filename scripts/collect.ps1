#requires -version 5.1
<#
  Bilibili watch-history collector.

  Strategy: launch a DEDICATED Edge profile against a local CDP port, then run
  the history API fetch from inside the page context (same origin as the API),
  so no cookie ever leaves the browser and no credential is written by us.

  The browser profile is the only credential store. We never read it directly.

  Modes:
    (default)   incremental collect, write jsonl, exit
    -Status     report login state only
    -Login      open a visible window for the one-time QR login, wait, then close
    -Full       ignore the incremental cursor, backfill up to -MaxPages

  NOTE: pure ASCII on purpose. Windows PowerShell 5.1 reads BOM-less .ps1 as GBK;
  any non-ASCII byte here would break parsing.
#>
[CmdletBinding()]
# ---------------------------------------------------------------------------
# MODIFICATION MAP (for humans and AI assistants editing this file)
#
#   config.json          paths, directory names, all user-facing text
#   llms.txt             quick map for AI readers (rules + risk list)
#   docs/                Chinese docs: data contract, AI handover, risks
#
# Hard rules:
#   1. This file must stay pure ASCII. PS 5.1 decodes BOM-less scripts with the
#      system ANSI code page; one CJK byte breaks the whole file silently.
#   2. PowerShell variables are case-insensitive: never let a loop variable
#      shadow a script-level name (e.g. `$top` vs the `[int]` parameter `$Top`).
#   3. Every schedulable script ends with an explicit `exit 0`.
#   4. New data sources: probe with `-Probe <url>` first, then copy the
#      `-Follow` branch as a template. Never guess field names.
# ---------------------------------------------------------------------------

param(
    [switch]$Login,
    [switch]$Status,
    [switch]$Full,
    [switch]$FavFolders,
    [switch]$Fav,
    [switch]$FavIncremental,
    [string[]]$FavOnly = @(),
    [switch]$NoCover,
    [int]$CoverWidth = 0,
    [int]$FavMaxPages = 0,
    [int]$FavFreshPages = 0,
    [int]$FavRollPages = 0,
    [switch]$IncludeLow,
    [int]$Top = 0,
    [switch]$Force,
    [int]$MaxPages = 40,
    [string]$Probe = '',
    [switch]$Follow,
    [switch]$WatchLater,
    [switch]$Dms,
    [int]$DmsLimit = 30,
    [switch]$FavCheck,
    [switch]$IncludeAllFollows,
    [switch]$Enrich,
    [int]$EnrichMax = 0,
    [int]$EnrichDelayMs = 0,
    [int]$Port = 9223,
    [int]$LoginTimeoutSec = 300,
    [switch]$Dynamic,
    [int]$DynamicPages = 2,
    [switch]$Collections,
    [int]$CollectedMaxPages = 80,
    [int]$CollectedDelayMs = 800,
    [switch]$CollectionDetails,
    [switch]$CollectionDetailForce,
    [int]$CollectionDetailMax = 0,
    [int]$CollectionDetailDelayMs = 1200,
    [switch]$UpDynamics,
    [switch]$UpDynAll,
    [int]$UpDynMax = 0,
    [int]$UpDynPages = 2,
    [int]$UpDynKeep = 30,
    [int]$UpDynDelayMs = 2000,
    [int]$UpDynCoolEvery = 10,
    [int]$UpDynCoolSec = 60,
    [int]$UpDynAbortAfter = 3
)

$ErrorActionPreference = 'Stop'
# --- encoding bootstrap -------------------------------------------------------
# A child PowerShell writes its output as UTF-8 while the parent decodes with
# the ANSI code page, which is how "access denied" turns into mojibake in an
# error dialog. Both sides agreeing on UTF-8 avoids that. A hidden process has
# no console, hence the catch.
try {
    $script:OutEncoding = New-Object System.Text.UTF8Encoding($false)
    [Console]::OutputEncoding = $script:OutEncoding
    $OutputEncoding = $script:OutEncoding
} catch { }
# -----------------------------------------------------------------------------
Set-StrictMode -Off
if ($Probe -and $Probe -notmatch '^https?://') {
    Write-Host 'Probe must be a full http(s) URL.'
    exit 2
}

$__biliScriptDir = Split-Path -Parent $PSCommandPath
$Root = $__biliScriptDir
$__biliRootProbe = $__biliScriptDir
while ($__biliRootProbe) {
    if (Test-Path -LiteralPath (Join-Path $__biliRootProbe 'lib\paths.ps1')) { $Root = $__biliRootProbe; break }
    $__biliRootParent = Split-Path -Parent $__biliRootProbe
    if (-not $__biliRootParent -or $__biliRootParent -eq $__biliRootProbe) { break }
    $__biliRootProbe = $__biliRootParent
}
$__biliPathsFile = Join-Path $Root 'lib\paths.ps1'
if (Test-Path -LiteralPath $__biliPathsFile) { . $__biliPathsFile } else {
    function Get-BiliScriptPath { param([string]$Name, [string]$Root = '') if (-not $Root) { $Root = $script:Root }; Join-Path $Root $Name }
}
$ConfigFile = Join-Path $Root 'config.json'

# Paths may contain Chinese, so they live in a UTF-8 config.json. This script
# itself stays pure ASCII: Windows PowerShell 5.1 would misread the bytes.
$Cfg = $null
if (Test-Path $ConfigFile) {
    try { $Cfg = [System.IO.File]::ReadAllText($ConfigFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json }
    catch { Write-Host "WARN: config.json unreadable, falling back to script folder." }
}
$DataRoot   = if ($Cfg -and $Cfg.DataRoot) { $Cfg.DataRoot } else { $Root }
# Distribution mode: login is opt-in. Missing key = local mode (enabled) for backward compatibility.
$script:LoginAllowed = $true
if ($Cfg -and ($Cfg.PSObject.Properties.Name -contains 'AllowLogin')) { $script:LoginAllowed = [bool]$Cfg.AllowLogin }

# Every non-ASCII path component comes from config.json. Nothing here may hold
# a literal non-ASCII byte, or PS 5.1 would decode the whole file as GBK.
function Get-DirName {
    # ---------------------------------------------------------------------------
param($Cfg, [string]$Key, [string]$Fallback)
    if ($Cfg -and $Cfg.Dirs) {
        $p = $Cfg.Dirs.PSObject.Properties[$Key]
        if ($p -and $p.Value) { return [string]$p.Value }
    }
    return $Fallback
}

$DirHistory = Join-Path $DataRoot (Get-DirName $Cfg 'History' 'data')
$DirFav     = Join-Path $DataRoot (Get-DirName $Cfg 'Fav' 'favorites')
$DirCover   = Join-Path $DataRoot (Get-DirName $Cfg 'Cover' 'covers')
$ProfileDir = Join-Path $DataRoot (Get-DirName $Cfg 'Profile' 'profile')
$LogDir     = Join-Path $DataRoot (Get-DirName $Cfg 'Log' 'logs')
$DirFollow  = Join-Path $DataRoot (Get-DirName $Cfg 'Follow' 'follows')
$DirDms     = Join-Path $DataRoot (Get-DirName $Cfg 'Dms' 'dms')
$DirHeat    = Join-Path $DataRoot (Get-DirName $Cfg 'Heat' 'heat')
$DirDetail  = Join-Path $DataRoot (Get-DirName $Cfg 'Detail' 'details')
. (Join-Path $Root 'lib\heat.ps1')
. (Join-Path $Root 'lib\detail.ps1')
. (Join-Path $Root 'lib\folders.ps1')
. (Join-Path $Root 'lib\updyn.ps1')
$StateFile  = Join-Path $DirHistory 'state.json'
$EdgeExe    = if ($Cfg -and $Cfg.BrowserExe) { [string]$Cfg.BrowserExe } else { 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' }
$HomeUrl    = 'https://www.bilibili.com/'
# Loading the homepage SPA costs ~700MB of renderer memory for no benefit; the
# API document is same-origin with the endpoints we call and renders in ~100MB.
$ApiUrl     = 'https://api.bilibili.com/x/web-interface/nav'

# User-facing strings live in config.json too (see above): one non-ASCII byte
# in this file is enough to break parsing under PS 5.1.
$Ui = [pscustomobject]@{
    masterFile   = 'favorites-master.jsonl'
    mdSummary    = '- items: {0} / invalid: {1} / updated: {2}'
    mdHeader     = '| # | title | uploader | duration | added | state | link |'
    mdSep        = '|---|---|---|---|---|---|---|'
    stateInvalid = 'invalid'
    stateOk      = 'ok'
    linkText     = 'link'
    progressFile = 'progress.json'
    watchLaterFile = 'watch-later.jsonl'
    dmsSessionsFile = 'dm-sessions.jsonl'
    heatFile = 'stats.jsonl'
    detailFile = 'details.jsonl'
}
if ($Cfg -and $Cfg.Text) {
    foreach ($p in $Cfg.Text.PSObject.Properties) {
        if ($Ui.PSObject.Properties[$p.Name]) { $Ui.($p.Name) = [string]$p.Value }
    }
}

foreach ($d in @($DirHistory, $DirFav, $DirCover, $ProfileDir, $LogDir, $DirFollow, $DirDms, $DirHeat, $DirDetail)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}

$HeatFile = Join-Path $DirHeat $Ui.heatFile
$DetailFile = Join-Path $DirDetail $Ui.detailFile
# Counters are free in the favourites response, but snapshotting every video
# every day would grow the file without bound. Config:
#   HeatEnabled = false -> do not snapshot at all
#   HeatMaxRows = N > 0 -> at most N new rows per run (default 5000), 0 = no cap
$HeatOn = $true
if ($Cfg -and $Cfg.PSObject.Properties['HeatEnabled'] -and $null -ne $Cfg.HeatEnabled) { $HeatOn = [bool]$Cfg.HeatEnabled }
$HeatMaxRows = 5000
if ($Cfg -and $Cfg.PSObject.Properties['HeatMaxRows'] -and $null -ne $Cfg.HeatMaxRows) { $HeatMaxRows = [int]$Cfg.HeatMaxRows }

# Enrichment budget: one request per video (~300 KB), so the default is a
# deliberately small 300 per run; the queue rotates by enriched_at, so the
# whole library still gets covered over time.
$EnrichBudget = 300
if ($Cfg -and $Cfg.PSObject.Properties['EnrichMax'] -and $null -ne $Cfg.EnrichMax) { $EnrichBudget = [int]$Cfg.EnrichMax }
$EnrichDelay = 600
if ($Cfg -and $Cfg.PSObject.Properties['EnrichDelayMs'] -and $null -ne $Cfg.EnrichDelayMs) { $EnrichDelay = [int]$Cfg.EnrichDelayMs }

$LogFile = Join-Path $LogDir ('collect-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')

function Write-Log {
    # ---------------------------------------------------------------------------
param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    try { [System.IO.File]::AppendAllText($LogFile, $line + "`r`n", (New-Object System.Text.UTF8Encoding($false))) } catch { }
}

# ---------------------------------------------------------------- CDP plumbing

function Wait-CdpReady {
    # ---------------------------------------------------------------------------
param([int]$Port, [int]$TimeoutSec = 40)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $lastErr = $null
    while ((Get-Date) -lt $deadline) {
        try {
            $v = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/version" -TimeoutSec 3
            if ($v.webSocketDebuggerUrl) { return $v }
        } catch { $lastErr = $_.Exception.Message }
        Start-Sleep -Milliseconds 400
    }
    throw "CDP never came up on port $Port. Last error: $lastErr"
}

function Get-PageTarget {
    # ---------------------------------------------------------------------------
param([int]$Port)
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        try {
            $targets = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/list" -TimeoutSec 3
            $page = @($targets | Where-Object { $_.type -eq 'page' }) | Select-Object -First 1
            if ($page -and $page.webSocketDebuggerUrl) { return $page }
        } catch { }
        Start-Sleep -Milliseconds 400
    }
    throw 'No page target exposed by CDP.'
}

function New-CdpSession {
    # ---------------------------------------------------------------------------
param([string]$WsUrl)
    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $ws.Options.KeepAliveInterval = [TimeSpan]::FromSeconds(20)
    $task = $ws.ConnectAsync([Uri]$WsUrl, [System.Threading.CancellationToken]::None)
    if (-not $task.Wait(15000)) { throw 'CDP websocket connect timed out.' }
    if ($ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) { throw "CDP websocket state: $($ws.State)" }
    return $ws
}

function Send-CdpRaw {
    # ---------------------------------------------------------------------------
param($Ws, [string]$Json)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Json)
    $seg = [System.ArraySegment[byte]]::new($bytes)
    $t = $Ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [System.Threading.CancellationToken]::None)
    if (-not $t.Wait(15000)) { throw 'CDP send timed out.' }
}

function Receive-CdpRaw {
    # ---------------------------------------------------------------------------
param($Ws, [int]$TimeoutMs = 180000)
    $buf = New-Object byte[] 131072
    $sb = New-Object System.Text.StringBuilder
    while ($true) {
        $seg = [System.ArraySegment[byte]]::new($buf)
        $t = $Ws.ReceiveAsync($seg, [System.Threading.CancellationToken]::None)
        if (-not $t.Wait($TimeoutMs)) { throw 'CDP receive timed out.' }
        $r = $t.Result
        if ($r.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { throw 'CDP closed the socket.' }
        [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($buf, 0, $r.Count))
        if ($r.EndOfMessage) { break }
    }
    return $sb.ToString()
}

$script:CdpId = 0

function Invoke-Cdp {
    # ---------------------------------------------------------------------------
param($Ws, [string]$Method, $Params = $null, [int]$TimeoutMs = 180000)
    $script:CdpId++
    $id = $script:CdpId
    $payload = @{ id = $id; method = $Method }
    if ($null -ne $Params) { $payload.params = $Params }
    Send-CdpRaw -Ws $Ws -Json ($payload | ConvertTo-Json -Depth 8 -Compress)
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ((Get-Date) -lt $deadline) {
        $msg = Receive-CdpRaw -Ws $Ws -TimeoutMs ([int][Math]::Max(1000, ($deadline - (Get-Date)).TotalMilliseconds))
        if ([string]::IsNullOrWhiteSpace($msg)) { continue }
        $obj = $msg | ConvertFrom-Json
        if ($obj.PSObject.Properties.Name -contains 'id' -and $obj.id -eq $id) {
            if ($obj.PSObject.Properties.Name -contains 'error') {
                throw ("CDP error on {0}: {1}" -f $Method, ($obj.error | ConvertTo-Json -Compress))
            }
            return $obj.result
        }
        # otherwise: a CDP event, ignore
    }
    throw "CDP call $Method timed out."
}

function Invoke-Js {
    # ---------------------------------------------------------------------------
param($Ws, [string]$Expression, [int]$TimeoutMs = 240000)
    $res = Invoke-Cdp -Ws $Ws -Method 'Runtime.evaluate' -Params @{
        expression    = $Expression
        awaitPromise  = $true
        returnByValue = $true
        userGesture   = $true
        timeout       = $TimeoutMs
    } -TimeoutMs $TimeoutMs
    if ($res.PSObject.Properties.Name -contains 'exceptionDetails' -and $null -ne $res.exceptionDetails) {
        throw ("JS exception: " + ($res.exceptionDetails | ConvertTo-Json -Depth 6 -Compress))
    }
    return $res.result.value
}

# ---------------------------------------------------------------- browser

function Set-PageUrl {
    # Point the tab at an explicit URL instead of trusting the launch argument.
    # ---------------------------------------------------------------------------
param($Ws, [string]$Url)
    $null = Invoke-Cdp -Ws $Ws -Method 'Page.navigate' -Params @{ url = $Url } -TimeoutMs 20000
}

function Wait-PageReady {
    # fetch() from an about:blank origin is blocked by CORS, so never call the
    # API before the tab has actually landed on a bilibili origin.
    # ---------------------------------------------------------------------------
param($Ws, [string]$ExpectHost = 'bilibili.com', [int]$TimeoutSec = 30)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $last = $null
    $errHits = 0
    while ((Get-Date) -lt $deadline) {
        try {
            $v = Invoke-Js -Ws $Ws -Expression 'JSON.stringify({s:document.readyState,h:location.href})' -TimeoutMs 8000
            $o = $v | ConvertFrom-Json
            $last = $o.h
            if ($o.s -eq 'complete' -and $o.h -like "*$ExpectHost*") { return $o.h }
            # A browser error page is terminal: the renderer already gave up on
            # the request, so sitting out the rest of the timeout only burns the
            # retry budget (2026-10-29 04:00: three attempts, ~63s each, all of
            # them on chrome-error). Two samples apart because a page in flight
            # can pass through an error document right before it redirects.
            if ($o.h -like 'chrome-error://*') {
                $errHits++
                if ($errHits -ge 2) { throw ('ERR_PAGE_LOAD: tab is on a browser error page (' + $o.h + ')') }
            }
        } catch {
            if ($_.Exception.Message -like 'ERR_PAGE_LOAD*') { throw }
            $last = $_.Exception.Message
        }
        Start-Sleep -Milliseconds 600
    }
    throw "page never reached a usable state (last href: $last)"
}

function Connect-PageSession {
    # One shot: grab the page target, connect, navigate once, wait until usable.
    # Prefers the lightweight API document; falls back to the homepage if that
    # ever fails to render as a page.
    # ---------------------------------------------------------------------------
param([int]$Port, [string]$Url = '', [int]$ReadyTimeout = 40)
    $target = Get-PageTarget -Port $Port
    $ws = New-CdpSession -WsUrl $target.webSocketDebuggerUrl
    $href = ''
    if (-not $Url) {
        try {
            Set-PageUrl -Ws $ws -Url $ApiUrl
            $href = Wait-PageReady -Ws $ws -ExpectHost 'bilibili.com' -TimeoutSec 20
        } catch { $href = '' }
        if (-not $href) {
            Set-PageUrl -Ws $ws -Url $HomeUrl
            $href = Wait-PageReady -Ws $ws -ExpectHost 'bilibili.com' -TimeoutSec $ReadyTimeout
        }
    } else {
        Set-PageUrl -Ws $ws -Url $Url
        $href = Wait-PageReady -Ws $ws -ExpectHost 'bilibili.com' -TimeoutSec $ReadyTimeout
    }
    return [pscustomobject]@{ Ws = $ws; Href = $href }
}

function Test-NetworkReachable {
    # Two independent probes on purpose. curl.exe is the reliable one here: a
    # Windows PowerShell 5.1 process on this machine cannot open an outbound TCP
    # socket at all (the connect dies with "access denied by socket permissions"
    # after ~30s, WFP/AV filter), while a curl.exe child of the same process
    # connects immediately. Invoke-WebRequest is kept as a second opinion
    # because it goes through .NET's HTTP stack, which is not always blocked the
    # same way. Either one succeeding means the platform is reachable.
    # ---------------------------------------------------------------------------
param([string]$Target = 'https://api.bilibili.com/x/web-interface/nav', [int]$TimeoutSec = 8)
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (Test-Path $curl) {
        try {
            $code = ('{0}' -f (& $curl -s -o NUL --max-time $TimeoutSec -w '%{http_code}' $Target 2>$null | Out-String)).Trim()
            if ($code -match '^[1-5][0-9][0-9]$') { return $true }
        } catch { }
    }
    try {
        $status = [int](Invoke-WebRequest -Uri $Target -UseBasicParsing -TimeoutSec $TimeoutSec).StatusCode
        if ($status -ge 100) { return $true }
    } catch { }
    return $false
}

function Wait-NetworkReady {
    # Wait before the browser exists, not inside it. A preflight poll is free;
    # a failure here reads as "network" in the log instead of "collector broken".
    # ---------------------------------------------------------------------------
param([int]$MaxSec = 180, [int]$IntervalSec = 15, [string]$Target = 'https://api.bilibili.com/x/web-interface/nav')
    if ($MaxSec -le 0) { return $true }
    $deadline = (Get-Date).AddSeconds($MaxSec)
    $probe = 0
    while ($true) {
        $probe++
        if (Test-NetworkReachable -Target $Target) {
            if ($probe -gt 1) { Write-Log ("network reachable after {0} probe(s)" -f $probe) }
            return $true
        }
        $left = [int][Math]::Ceiling(($deadline - (Get-Date)).TotalSeconds)
        if ($left -le 0) {
            Write-Log ("network still unreachable after {0}s; continuing anyway" -f $MaxSec) 'WARN'
            return $false
        }
        $nap = [Math]::Min($IntervalSec, $left)
        Write-Log ("network unreachable (probe {0}); retrying in {1}s" -f $probe, $nap) 'WARN'
        Start-Sleep -Seconds $nap
    }
}

function Test-BrowserAlive {
    # ---------------------------------------------------------------------------
param([string]$ProfileDir)
    $n = @(Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" |
           Where-Object { $_.CommandLine -and $_.CommandLine -like "*$ProfileDir*" }).Count
    return ($n -gt 0)
}

function Invoke-JsRetry {
    # Reconnects from scratch between attempts: a dead tab kills the websocket,
    # and reusing it is the one failure mode we actually hit.
    # ---------------------------------------------------------------------------
param([int]$Port, [string]$Expression, [int]$TimeoutMs = 240000, [int]$Attempts = 3, [string]$PageUrl = '')
    $lastErr = $null
    for ($i = 1; $i -le $Attempts; $i++) {
        $ses = $null
        try {
            # PageUrl lets a branch run its fetch from the web origin (e.g. https://www.bilibili.com/)
            # instead of the default lightweight API document; the space dynamic feed needs it.
            if ($PageUrl) { $ses = Connect-PageSession -Port $Port -Url $PageUrl } else { $ses = Connect-PageSession -Port $Port }
            Write-Log ("page ready: {0}" -f $ses.Href)
            $out = Invoke-Js -Ws $ses.Ws -Expression $Expression -TimeoutMs $TimeoutMs
            return $out
        }
        catch {
            $lastErr = $_.Exception.Message
            Write-Log ("attempt {0}/{1} failed: {2}" -f $i, $Attempts, $lastErr) 'WARN'
            Start-Sleep -Seconds 2
        }
        finally {
            if ($ses -and $ses.Ws) { try { $ses.Ws.Dispose() } catch { } }
        }
    }
    throw "all $Attempts attempts failed. Last: $lastErr"
}

function Start-Browser {
    # ---------------------------------------------------------------------------
param([string]$Url, [switch]$Visible)
    $existing = @(Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" |
                  Where-Object { $_.CommandLine -and $_.CommandLine -like "*$ProfileDir*" })
    if ($existing.Count -gt 0) {
        throw "A collector browser is already running for this profile (pid $($existing[0].ProcessId)). Close it first."
    }
    $argList = @(
        "--remote-debugging-port=$Port",
        "--user-data-dir=`"$ProfileDir`"",
        '--no-first-run',
        '--no-default-browser-check',
        '--disable-features=msEdgeFirstRunExperience,msEdgeSidebarV2',
        '--disable-background-networking',
        '--disable-sync',
        '--no-service-autorun',
        '--password-store=basic',
        '--disable-component-update'
    )
    if (-not $Visible) {
        $argList += '--window-position=-32000,-32000'
        $argList += '--window-size=1024,768'
    }
    else {
        # Edge persists window geometry in the profile, so an off-screen position
        # from a headless run would be restored here. Force a sane on-screen spot.
        $argList += '--window-position=160,120'
        $argList += '--window-size=1280,900'
    }
    $argList += 'about:blank'
    $proc = Start-Process -FilePath $EdgeExe -ArgumentList $argList -PassThru
    return $proc
}

function Stop-Browser {
    # ---------------------------------------------------------------------------
param([int]$Port, $Proc)
    try {
        $v = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/version" -TimeoutSec 3
        if ($v.webSocketDebuggerUrl) {
            try {
                $ws = New-CdpSession -WsUrl $v.webSocketDebuggerUrl
                [void](Invoke-Cdp -Ws $ws -Method 'Browser.close' -TimeoutMs 8000)
                $ws.Dispose()
            } catch { }
        }
    } catch { }
    Start-Sleep -Seconds 2
    $left = @(Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" |
              Where-Object { $_.CommandLine -and $_.CommandLine -like "*$ProfileDir*" })
    foreach ($p in $left) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue } catch { }
    }
    if ($left.Count -gt 0) { Write-Log "Force-killed $($left.Count) leftover browser process(es)." 'WARN' }
}

# ---------------------------------------------------------------- page scripts

$JsLoginCheck = @'
(async () => {
  try {
    const r = await fetch('https://api.bilibili.com/x/web-interface/nav', { credentials: 'include' });
    const j = await r.json();
    return JSON.stringify({ isLogin: !!(j.data && j.data.isLogin), code: j.code, mid: (j.data || {}).mid || 0, uname: (j.data || {}).uname || '' });
  } catch (e) { return JSON.stringify({ isLogin: false, code: -999, error: String(e) }); }
})()
'@

$JsProbe = @'
(async () => {
  try {
    const r = await fetch('__URL__', { credentials: 'include' });
    const t = await r.text();
    return JSON.stringify({ status: r.status, body: t.slice(0, __LIMIT__) });
  } catch (e) { return JSON.stringify({ status: -1, error: String(e) }); }
})()
'@

$JsWatchLater = @'
(async () => {
  try {
    const r = await fetch('https://api.bilibili.com/x/v2/history/toview', { credentials: 'include' });
    const j = await r.json();
    if (j.code !== 0) { return JSON.stringify({ ok: false, code: j.code, message: j.message }); }
    const d = j.data || {};
    const list = (d.list || []).map(function (it) {
      const o = it.owner || {};
      return { bvid: it.bvid || '', aid: it.aid || 0, title: it.title || '',
        author: o.name || '', author_mid: o.mid || 0, tag: it.tname || '',
        duration: it.duration || 0,
        progress: (typeof it.progress === 'number' ? it.progress : null),
        add_at: it.add_at || 0, pubdate: it.pubdate || 0 };
    });
    return JSON.stringify({ ok: true, count: d.count || 0, list: list });
  } catch (e) { return JSON.stringify({ ok: false, error: String(e) }); }
})()
@'

$JsFavFolders = @'
(async () => {
  try {
    const nav = await fetch('https://api.bilibili.com/x/web-interface/nav', { credentials: 'include' });
    const nj = await nav.json();
    if (!nj.data || nj.data.isLogin !== true) { return JSON.stringify({ ok: false, error: 'not_logged_in', code: nj.code }); }
    const mid = nj.data.mid;
    const r = await fetch('https://api.bilibili.com/x/v3/fav/folder/created/list-all?up_mid=' + mid, { credentials: 'include' });
    const j = await r.json();
    if (j.code !== 0) { return JSON.stringify({ ok: false, error: 'api', code: j.code, message: j.message }); }
    const list = (j.data && j.data.list) || [];
    // Keep the API order: it is the user's own folder order on Bilibili.
    const folders = list.map(function (f) {
      return { id: f.id, fid: f.fid, title: f.title, count: f.media_count, attr: f.attr, state: f.state };
    });
    return JSON.stringify({ ok: true, mid: mid, uname: nj.data.uname || '', folders: folders });
  } catch (e) { return JSON.stringify({ ok: false, error: 'exception', message: String(e) }); }
})()
'@

$JsCollect = @'
(async () => {
  const MAX = __MAX_PAGES__;
  const SINCE = __SINCE__;
  try {
    const nav = await fetch('https://api.bilibili.com/x/web-interface/nav', { credentials: 'include' });
    const nj = await nav.json();
    if (!nj.data || nj.data.isLogin !== true) {
      return JSON.stringify({ ok: false, error: 'not_logged_in', code: nj.code, mid: 0 });
    }
    const out = [];
    const seen = new Set();
    let max = 0, viewAt = 0, pages = 0, stopped = false, oldStreak = 0;
    while (pages < MAX && !stopped) {
      let url = 'https://api.bilibili.com/x/web-interface/history/cursor?ps=30&type=archive';
      if (max > 0) { url += '&max=' + max + '&view_at=' + viewAt; }
      const r = await fetch(url, { credentials: 'include' });
      const j = await r.json();
      if (j.code !== 0) {
        return JSON.stringify({ ok: false, error: 'api', code: j.code, message: j.message, mid: nj.data.mid, list: out, pages: pages });
      }
      const list = (j.data && j.data.list) || [];
      if (list.length === 0) { break; }
      for (const it of list) {
        const va = it.view_at || 0;
        // Bilibili does not return history in strict time order: stale PGC
        // (bangumi/movie) entries can surface between fresh ones. So require a
        // long run of old items before assuming the cursor is caught up.
        if (SINCE > 0 && va <= SINCE) {
          oldStreak++;
          if (oldStreak >= 60) { stopped = true; break; }
          continue;
        }
        oldStreak = 0;
        const hist = it.history || {};
        const bvid = it.bvid || hist.bvid || '';
        const aid = hist.oid || 0;
        const key = va + '|' + (bvid || aid || it.title || '');
        if (seen.has(key)) { continue; }
        seen.add(key);
        out.push({
          view_at: va,
          bvid: bvid,
          aid: aid,
          title: it.title || '',
          author: it.author_name || '',
          author_mid: it.author_mid || 0,
          tag: it.tag_name || '',
          duration: it.duration || 0,
          progress: (typeof it.progress === 'number' ? it.progress : null),
          is_finish: it.is_finish || 0,
          completion: (typeof it.progress === 'number' && it.progress > 0 && it.duration > 0)
            ? Math.min(1, it.progress / it.duration) : null,
          completed: (typeof it.progress === 'number' && it.progress > 0 && it.duration > 0)
            ? (it.progress / it.duration >= 0.9) : false,
          videos: it.videos || 1,
          business: hist.business || 'archive'
        });
      }
      const c = (j.data && j.data.cursor) || {};
      max = c.max || 0;
      viewAt = c.view_at || 0;
      pages++;
      if (list.length < 30) { break; }
      await new Promise(function (res) { setTimeout(res, 400); });
    }
    return JSON.stringify({ ok: true, mid: nj.data.mid, uname: nj.data.uname || '', list: out, pages: pages, stopped_at_since: stopped });
  } catch (e) {
    return JSON.stringify({ ok: false, error: 'exception', message: String(e) });
  }
})()
'@

# ---------------------------------------------------------------- state

function Read-State {
    $s = [pscustomobject]@{ lastViewAt = 0; lastRun = $null; total = 0; mid = 0 }
    if (Test-Path $StateFile) {
        try {
            $j = Get-Content $StateFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($j.PSObject.Properties.Name -contains 'lastViewAt') { $s.lastViewAt = [int64]$j.lastViewAt }
            if ($j.PSObject.Properties.Name -contains 'lastRun')    { $s.lastRun    = $j.lastRun }
            if ($j.PSObject.Properties.Name -contains 'total')      { $s.total      = [int]$j.total }
            if ($j.PSObject.Properties.Name -contains 'mid')        { $s.mid        = [int64]$j.mid }
        } catch { Write-Log "state.json unreadable, starting fresh: $($_.Exception.Message)" 'WARN' }
    }
    return $s
}

function Write-State {
    # ---------------------------------------------------------------------------
param($State)
    $State | ConvertTo-Json -Depth 5 | Set-Content -Path $StateFile -Encoding UTF8
}

function Write-RunResult {
    # Machine-readable run summary. Downstream tools should read this file
    # instead of parsing console output; `schema` is bumped on breaking changes.
    # ---------------------------------------------------------------------------
param([string]$Mode, [int]$ExitCode, [hashtable]$Extra)
    $obj = [ordered]@{
        schema   = 1
        mode     = $Mode
        exit     = $ExitCode
        finished = (Get-Date).ToString('o')
    }
    if ($Extra) { foreach ($k in $Extra.Keys) { $obj[$k] = $Extra[$k] } }
    try {
        $path = Join-Path $DataRoot 'last-result.json'
        [System.IO.File]::WriteAllText($path, ($obj | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}

function Show-InvalidToast {
    # System toast when a favourites scan finds newly dead items. Best effort:
    # any WinRT failure just returns $false and the scan result is unaffected.
    # Chinese text is built from code points because this file must stay ASCII.
param([int]$Count)
    try {
        Add-Type -AssemblyName System.Runtime.WindowsRuntime -ErrorAction Stop
        $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
        $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
        $aumid = 'Bimpression'
        $reg = 'HKCU:\Software\Classes\AppUserModelId\' + $aumid
        if (-not (Test-Path $reg)) {
            New-Item -Path $reg -Force | Out-Null
            New-ItemProperty -Path $reg -Name 'DisplayName' -Value 'Bimpression' -PropertyType String -Force | Out-Null
        }
        $title = 'B impression - ' + [string][char]0x65B0 + [string][char]0x53D1 + [string][char]0x73B0 + [string][char]0x5931 + [string][char]0x6548
        $body = [string]$Count + ' ' + [string][char]0x6761 + [string][char]0x6536 + [string][char]0x85CF + [string][char]0x65B0 + [string][char]0x5931 + [string][char]0x6548
        $safeTitle = [System.Security.SecurityElement]::Escape($title)
        $safeBody = [System.Security.SecurityElement]::Escape($body)
        $xml = '<toast><visual><binding template="ToastGeneric"><text>' + $safeTitle + '</text><text>' + $safeBody + '</text></binding></visual></toast>'
        $doc = New-Object Windows.Data.Xml.Dom.XmlDocument
        $doc.LoadXml($xml)
        $toast = New-Object Windows.UI.Notifications.ToastNotification $doc
        [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($aumid).Show($toast)
        return $true
    } catch {
        Write-Log ('invalid toast unavailable: ' + $_.Exception.Message) 'WARN'
        return $false
    }
}

function Get-RecordKey {
    # ---------------------------------------------------------------------------
param($Rec)
    $id = if ($Rec.bvid) { $Rec.bvid } elseif ($Rec.aid) { [string]$Rec.aid } else { $Rec.title }
    return ([string]$Rec.view_at) + '|' + $id
}

function Append-Records {
    # Dedupe against what is already on disk, not just within this run: the
    # incremental cursor deliberately overlaps by a couple of minutes so that
    # items sharing the boundary second are never lost.
    # ---------------------------------------------------------------------------
param([object[]]$Records)
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $byMonth = @{}
    foreach ($rec in $Records) {
        $dt = [DateTimeOffset]::FromUnixTimeSeconds([int64]$rec.view_at).ToLocalTime()
        $m = $dt.ToString('yyyy-MM')
        if (-not $byMonth.ContainsKey($m)) { $byMonth[$m] = New-Object System.Collections.ArrayList }
        [void]$byMonth[$m].Add($rec)
    }
    $written = 0
    $skipped = 0
    $inKeys = New-Object 'System.Collections.Generic.HashSet[string]'
    $inDup = 0
    foreach ($rec in $Records) {
        if (-not $inKeys.Add((Get-RecordKey -Rec $rec))) { $inDup++ }
    }
    if ($inDup -gt 0) { Write-Log ("input contained {0} duplicate key(s) out of {1}" -f $inDup, $Records.Count) 'WARN' }
    foreach ($m in ($byMonth.Keys | Sort-Object)) {
        $path = Join-Path $DirHistory ($m + '.jsonl')
        $existing = New-Object 'System.Collections.Generic.HashSet[string]'
        if (Test-Path $path) {
            foreach ($line in [System.IO.File]::ReadLines($path)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                try { $o = $line | ConvertFrom-Json; [void]$existing.Add((Get-RecordKey -Rec $o)) } catch { }
            }
        }
        $sb = New-Object System.Text.StringBuilder
        foreach ($rec in $byMonth[$m]) {
            $k = Get-RecordKey -Rec $rec
            if ($existing.Contains($k)) { $skipped++; continue }
            [void]$existing.Add($k)
            [void]$sb.Append(($rec | ConvertTo-Json -Depth 5 -Compress) + "`n")
            $written++
        }
        if ($sb.Length -gt 0) {
            [System.IO.File]::AppendAllText($path, $sb.ToString(), $utf8)
        }
    }
    return [pscustomobject]@{ Written = $written; Skipped = $skipped }
}

# ---------------------------------------------------------------- favorites

$JsFavPage = @'
(async () => {
  const MEDIA_ID = __MEDIA_ID__;
  const MAXPAGES = __MAX_PAGES__;
  const DELAY_MIN = __DELAY_MIN__;
  const DELAY_MAX = __DELAY_MAX__;
  const INCREMENTAL = __INCREMENTAL__;
  const KNOWN = new Set(__KNOWN__);
  try {
    const out = [];
    let pn = __START_PAGE__, pages = 0, exhausted = false, stopped = false, fresh = 0;
    while (pages < MAXPAGES) {
      const url = 'https://api.bilibili.com/x/v3/fav/resource/list?media_id=' + MEDIA_ID +
                  '&pn=' + pn + '&ps=20&platform=web&order=mtime&type=0&tid=0';
      const r = await fetch(url, { credentials: 'include' });
      const j = await r.json();
      if (j.code !== 0) {
        return JSON.stringify({ ok: false, error: 'api', code: j.code, message: j.message, list: out, pages: pages });
      }
      const d = j.data || {};
      const medias = d.medias || [];
      for (const m of medias) {
        if (INCREMENTAL && m.bvid && !KNOWN.has(m.bvid)) { fresh++; }
        const up = m.upper || {};
        const attr = m.attr || 0;
        const ci = m.cnt_info || {};
        out.push({
          bvid: m.bvid || '',
          aid: m.id || 0,
          type: m.type || 0,
          title: m.title || '',
          cover: m.cover || '',
          upper: up.name || '',
          upper_mid: up.mid || 0,
          duration: m.duration || 0,
          pubtime: m.pubtime || 0,
          fav_time: m.fav_time || m.ctime || 0,
          attr: attr,
          invalid: ((attr & 1) === 1) || !m.cover,
          intro: (m.intro || '').slice(0, 120),
          link: m.link || '',
          play: ci.play || 0,
          danmaku: ci.danmaku || 0,
          fav_count: ci.collect || 0
        });
      }
      pages++;
      if (!d.has_more || medias.length === 0) { exhausted = true; break; }
      // Incremental: the list is ordered by fav_time desc, so once a whole page
      // is already on disk there is nothing older worth fetching.
      if (INCREMENTAL && fresh === 0) { stopped = true; break; }
      pn++;
      await new Promise(function (res) {
        setTimeout(res, DELAY_MIN + Math.floor(Math.random() * Math.max(1, DELAY_MAX - DELAY_MIN)));
      });
    }
    return JSON.stringify({ ok: true, media_id: MEDIA_ID, list: out, pages: pages, exhausted: exhausted, stopped: stopped });
  } catch (e) {
    return JSON.stringify({ ok: false, error: 'exception', message: String(e), list: [], pages: 0 });
  }
})()
'@

function Get-FavKey {
    # ---------------------------------------------------------------------------
param($Rec)
    if ($Rec.bvid) { return [string]$Rec.bvid }
    if ($Rec.aid) { return 'av' + [string]$Rec.aid }
    return 'unknown'
}

function Get-SafeFileName {
    # ---------------------------------------------------------------------------
param([string]$Name)
    $bad = [System.IO.Path]::GetInvalidFileNameChars()
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Name.ToCharArray()) {
        if ($bad -contains $ch) { [void]$sb.Append('_') } else { [void]$sb.Append($ch) }
    }
    $s = $sb.ToString().Trim()
    if ($s.Length -gt 80) { $s = $s.Substring(0, 80) }
    if (-not $s) { $s = 'untitled' }
    return $s
}

function Read-LinesShared {
    # Open for read while allowing a concurrent writer: a collection run may be
    # replacing the master table at the very moment a reader starts.
    param([string]$Path)
    $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
    $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
    try {
        while ($null -ne ($line = $sr.ReadLine())) { $line }
    } finally {
        $sr.Dispose()
        $fs.Dispose()
    }
}

function Read-FavMaster {
    $map = [ordered]@{}
    $path = Join-Path $DirFav $Ui.masterFile
    if (-not (Test-Path $path)) { return $map }
    foreach ($line in (Read-LinesShared $path)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try {
            $o = $line | ConvertFrom-Json
            $map[(Get-FavKey $o)] = $o
        } catch { }
    }
    return $map
}

function Write-AllTextRetry {
    # ---------------------------------------------------------------------------
    # Readers (doctor / query / the tray) may hold the master table open with a
    # sharing mode that blocks the writer. A transient violation must not kill
    # the whole collection run: retry with backoff. Readers are short-lived, the
    # write is the only long operation.
    param([string]$Path, [string]$Text, [System.Text.Encoding]$Enc, [int]$Attempts = 6)
    $delay = 200
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            [System.IO.File]::WriteAllText($Path, $Text, $Enc)
            return
        } catch [System.IO.IOException] {
            if ($i -ge $Attempts) {
                Write-Log ("give up writing after {0} attempt(s): {1}" -f $i, $Path) 'ERROR'
                throw
            }
            Write-Log ("file busy, retry {0}/{1} in {2} ms" -f $i, $Attempts, $delay) 'WARN'
            Start-Sleep -Milliseconds $delay
            $delay = [Math]::Min($delay * 2, 2000)
        }
    }
}

function Write-FavMaster {
    # ---------------------------------------------------------------------------
param($Map)
    $path = Join-Path $DirFav $Ui.masterFile
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $sb = New-Object System.Text.StringBuilder
    $items = @($Map.Values) | Sort-Object { [int64]$_.fav_time } -Descending
    foreach ($o in $items) {
        [void]$sb.Append(($o | ConvertTo-Json -Depth 5 -Compress) + "`n")
    }
    Write-AllTextRetry -Path $path -Text $sb.ToString() -Enc $utf8
    return $items.Count
}

function Write-FavMarkdown {
    # ---------------------------------------------------------------------------
param($Map, [string]$FolderTitle, [long]$FolderId)
    $items = @($Map.Values) | Where-Object { [long]$_.folder_id -eq $FolderId } |
             Sort-Object { [int64]$_.fav_time } -Descending
    $path = Join-Path $DirFav ((Get-SafeFileName $FolderTitle) + '.md')
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $sb = New-Object System.Text.StringBuilder
    $bad = @($items | Where-Object { $_.invalid }).Count
    [void]$sb.AppendLine('# ' + $FolderTitle)
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine(($Ui.mdSummary -f $items.Count, $bad, (Get-Date -Format 'yyyy-MM-dd HH:mm')))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine($Ui.mdHeader)
    [void]$sb.AppendLine($Ui.mdSep)
    $i = 0
    foreach ($it in $items) {
        $i++
        $t = ([string]$it.title) -replace '\|', '\|'
        $u = ([string]$it.upper) -replace '\|', '\|'
        $mins = [math]::Floor(([int]$it.duration) / 60)
        $secs = ([int]$it.duration) % 60
        $dur = '{0}:{1:00}' -f $mins, $secs
        $ft = if ([int64]$it.fav_time -gt 0) { [DateTimeOffset]::FromUnixTimeSeconds([int64]$it.fav_time).ToLocalTime().ToString('yyyy-MM-dd') } else { '' }
        $state = if ($it.invalid) { $Ui.stateInvalid } else { $Ui.stateOk }
        $link = if ($it.bvid) { 'https://www.bilibili.com/video/' + $it.bvid } else { 'https://www.bilibili.com/video/av' + $it.aid }
        [void]$sb.AppendLine(('| {0} | {1} | {2} | {3} | {4} | {5} | [{6}]({7}) |' -f $i, $t, $u, $dur, $ft, $state, $Ui.linkText, $link))
    }
    [System.IO.File]::WriteAllText($path, $sb.ToString(), $utf8)
    return $items.Count
}

function Save-CoverFile {
    # ---------------------------------------------------------------------------
param([string]$Url, [string]$OutFile, [int]$Width = 320)
    if (-not $Url) { return $false }
    if (Test-Path $OutFile) { return $true }
    $u = $Url.Trim()
    if ($u -notmatch '^https?://') { $u = 'https://' + $u }
    $h = [int]($Width * 0.625)
    $sized = $u + ('@' + $Width + 'w_' + $h + 'h_1c.webp')
    try {
        Invoke-WebRequest -Uri $sized -OutFile $OutFile -UseBasicParsing -TimeoutSec 20 `
            -Headers @{ 'User-Agent' = 'Mozilla/5.0'; 'Referer' = 'https://www.bilibili.com/' } | Out-Null
        return $true
    } catch {
        try {
            Invoke-WebRequest -Uri $u -OutFile $OutFile -UseBasicParsing -TimeoutSec 20 `
                -Headers @{ 'User-Agent' = 'Mozilla/5.0'; 'Referer' = 'https://www.bilibili.com/' } | Out-Null
            return $true
        } catch { return $false }
    }
}

function Read-FavCheckpoint {
    $p = Join-Path $DirFav $Ui.progressFile
    $h = @{}
    if (-not (Test-Path $p)) { return $h }
    try {
        $j = [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        foreach ($prop in $j.PSObject.Properties) { $h[$prop.Name] = [string]$prop.Value }
    } catch { Write-Log ("checkpoint unreadable, starting fresh: " + $_.Exception.Message) 'WARN' }
    return $h
}

function Write-FavCheckpoint {
    # ---------------------------------------------------------------------------
param($Map)
    $p = Join-Path $DirFav $Ui.progressFile
    $o = [ordered]@{}
    foreach ($k in ($Map.Keys | Sort-Object)) { $o[$k] = $Map[$k] }
    [System.IO.File]::WriteAllText($p, ($o | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
}

function Save-CoversBulk {
    # Sequential downloads cost ~2h for a full 13k archive, so fan out across
    # runspaces. Every file already on disk is skipped, which makes this pass
    # resumable after a crash or a manual stop.
    # ---------------------------------------------------------------------------
param([object[]]$Jobs, [int]$Width = 320, [int]$Throttle = 6)
    $body = {
        # ---------------------------------------------------------------------------
param($payload, $Width)
        $h = [int]($Width * 0.625)
        $ok = 0; $fail = 0
        $hdr = @{ 'User-Agent' = 'Mozilla/5.0'; 'Referer' = 'https://www.bilibili.com/' }
        foreach ($j in $payload.items) {
            $u = [string]$j.url
            if ($u -notmatch '^https?://') { $u = 'https://' + $u }
            $sized = $u + ('@' + $Width + 'w_' + $h + 'h_1c.webp')
            $done = $false
            try {
                Invoke-WebRequest -Uri $sized -OutFile $j.dest -UseBasicParsing -TimeoutSec 20 -Headers $hdr | Out-Null
                $done = $true
            } catch {
                try {
                    Invoke-WebRequest -Uri $u -OutFile $j.dest -UseBasicParsing -TimeoutSec 20 -Headers $hdr | Out-Null
                    $done = $true
                } catch { }
            }
            if ($done) { $ok++ } else { $fail++ }
        }
        return @($ok, $fail)
    }
    $n = [int][Math]::Ceiling($Jobs.Count / [double]$Throttle)
    if ($n -lt 1) { $n = 1 }
    $chunks = @()
    for ($i = 0; $i -lt $Throttle; $i++) {
        $start = $i * $n
        if ($start -ge $Jobs.Count) { break }
        $end = [Math]::Min($start + $n - 1, $Jobs.Count - 1)
        $chunks += , @($Jobs[$start..$end])
    }
    $pool = [runspacefactory]::CreateRunspacePool(1, [Math]::Max(1, $chunks.Count))
    $pool.Open()
    $handles = @()
    foreach ($c in $chunks) {
        $ps = [powershell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($body).AddArgument([pscustomobject]@{ items = $c }).AddArgument($Width)
        $handles += [pscustomobject]@{ PS = $ps; H = $ps.BeginInvoke() }
    }
    $ok = 0; $fail = 0; $done = 0
    foreach ($hnd in $handles) {
        try {
            $out = $hnd.PS.EndInvoke($hnd.H)
            if ($out -and $out.Count -ge 2) { $ok += [int]$out[0]; $fail += [int]$out[1] }
        } catch { Write-Log ("cover batch error: " + $_.Exception.Message) 'WARN' }
        $hnd.PS.Dispose()
        $done++
        Write-Log ("  cover batch {0}/{1} finished (ok={2} fail={3})" -f $done, $handles.Count, $ok, $fail)
    }
    $pool.Close()
    $pool.Dispose()
    return @($ok, $fail)
}

function Get-FavFolders {
    # Fetch the folder list through the generic probe + PowerShell parsing.
    # A dedicated JS block here kept returning an empty string, so this path is
    # deliberately dumb: raw JSON out, ConvertFrom-Json in.
    param([int]$Port)
    $st = (Invoke-JsRetry -Port $Port -Expression $JsLoginCheck -TimeoutMs 30000) | ConvertFrom-Json
    if (-not $st.isLogin) { return $null }
    $u = 'https://api.bilibili.com/x/v3/fav/folder/created/list-all?up_mid=' + $st.mid
    $env1 = (Invoke-JsRetry -Port $Port -Expression ($JsProbe.Replace('__URL__', $u).Replace('__LIMIT__', '2000000')) -TimeoutMs 60000) | ConvertFrom-Json
    $body = $env1.body | ConvertFrom-Json
    if ($body.code -ne 0) { Write-Log ('folder list api failed: ' + $body.code) 'ERROR'; return $null }
    $list = @($body.data.list)
    $out = @()
    foreach ($f1 in $list) {
        $out += [pscustomobject]@{ id = $f1.id; fid = $f1.fid; title = $f1.title; count = $f1.media_count; attr = $f1.attr; state = $f1.state }
    }
    return $out
    $null = $Port
}

function Invoke-FavCollect {
    # ---------------------------------------------------------------------------
param([int]$Port, [object[]]$Folders, [int]$MaxPages, [int]$CoverWidth, [bool]$WithCover, [switch]$Force, [int]$FreshPages = 0, [int]$RollPages = 0)

    $master = Read-FavMaster
    Write-Log ("master loaded: {0} existing favorite(s)" -f $master.Count)
    $ck = Read-FavCheckpoint
    if ($Force) { $ck = @{} ; Write-Log 'force mode: checkpoint ignored' }
    $now = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    $grandNew = 0
    $grandInv = 0
    $grandNewInvalid = 0

    foreach ($folder in $Folders) {
        # Separate checkpoint lanes: the quick incremental run and the full /
        # rolling run must not silence each other when they are 30 min apart.
        $ckKey = $(if ($FavIncremental) { 'q:' + [string]$folder.id } else { 'f:' + [string]$folder.id })
        $lastAt = ''
        if ($ck.ContainsKey($ckKey)) { $lastAt = [string]$ck[$ckKey] }
        elseif ($ck.ContainsKey([string]$folder.id)) { $lastAt = [string]$ck[[string]$folder.id] }
        if (-not $Force -and $lastAt) {
            $ts = [datetime]::MinValue
            if ([datetime]::TryParse($lastAt, [ref]$ts) -and (((Get-Date) - $ts).TotalHours -lt 12)) {
                Write-Log ("skip '{0}' id={1}: done at {2}" -f $folder.title, $folder.id, $ts.ToString('HH:mm:ss'))
                continue
            }
        }
        $pages = [int][Math]::Ceiling([double]$folder.count / 20.0) + 2
        if ($MaxPages -gt 0 -and $pages -gt $MaxPages -and $RollPages -le 0 -and $FreshPages -le 0) { $pages = $MaxPages }
        Write-Log ("folder '{0}' id={1} count={2} pages<={3}" -f $folder.title, $folder.id, $folder.count, $pages)

        # Incremental mode needs the bvids already known for THIS folder; the
        # list is ordered by fav_time desc, so the first all-known page means
        # there is nothing new below it.
        $knownJson = '[]'
        if ($FavIncremental) {
            # Global set, not per folder: folder_id only points at the last folder
            # that saw a video, so a per-folder set misses every video that also
            # lives elsewhere and the early stop never fires. Measured 00:19: a
            # 1000-item folder paged all 52 pages before the timeout.
            if ($null -eq $script:FavKnownAll) {
                $bv = @($master.Values | Where-Object { $_.bvid } | ForEach-Object { [string]$_.bvid })
                $script:FavKnownAll = $(if ($bv.Count -gt 0) { '["' + ($bv -join '","') + '"]' } else { '[]' })
            }
            $knownJson = $script:FavKnownAll
        }
        $items = @()
        $scanPages = 0
        $exhausted = $false
        $stopped = $false
        $rollNext = 0
        if ($FreshPages -gt 0) {
            # Newest favourites come first (order=mtime): the daily high-value
            # slice for videos that were added recently and can disappear fast.
            $fexpr = $JsFavPage.Replace('__MEDIA_ID__', [string]$folder.id).Replace('__MAX_PAGES__', [string]$FreshPages).Replace('__START_PAGE__', '1').Replace('__DELAY_MIN__', '1200').Replace('__DELAY_MAX__', '2000').Replace('__INCREMENTAL__', $(if ($FavIncremental) { 'true' } else { 'false' })).Replace('__KNOWN__', $knownJson)
            $fto = 60000 + ($FreshPages * 2500)
            $fr = (Invoke-JsRetry -Port $Port -Expression $fexpr -TimeoutMs $fto) | ConvertFrom-Json
            if ($fr.ok) {
                $items += @($fr.list)
                $scanPages += [int]$fr.pages
                if ($fr.exhausted) { $exhausted = $true }
            } else {
                Write-Log ("folder '{0}' fresh slice failed: {1} {2}" -f $folder.title, $fr.error, $fr.message) 'ERROR'
            }
        }
        if ($RollPages -gt 0 -and [string]$folder.level -ne 'daily') {
            # Old favourites: one page cursor per folder, wraps to page 1 at the
            # end, so a full pass happens every ceil(pages/RollPages) days.
            $startPage = 1
            $rollKey = 'roll:' + [string]$folder.id
            if ($ck.ContainsKey($rollKey)) {
                $tmp = 0
                if ([int]::TryParse([string]$ck[$rollKey], [ref]$tmp)) { $startPage = $tmp }
            }
            if ($startPage -lt 1 -or $startPage -gt $pages) { $startPage = 1 }
            $rexpr = $JsFavPage.Replace('__MEDIA_ID__', [string]$folder.id).Replace('__MAX_PAGES__', [string]$RollPages).Replace('__START_PAGE__', [string]$startPage).Replace('__DELAY_MIN__', '1200').Replace('__DELAY_MAX__', '2000').Replace('__INCREMENTAL__', $(if ($FavIncremental) { 'true' } else { 'false' })).Replace('__KNOWN__', $knownJson)
            $rto = 60000 + ($RollPages * 2500)
            $rr = (Invoke-JsRetry -Port $Port -Expression $rexpr -TimeoutMs $rto) | ConvertFrom-Json
            if ($rr.ok) {
                $items += @($rr.list)
                $scanPages += [int]$rr.pages
                if ($rr.exhausted) { $exhausted = $true }
                if ($rr.stopped) { $stopped = $true }
                $rollNext = $startPage + [int]$rr.pages
                if ($rollNext -gt $pages) { $rollNext = 1 }
            } else {
                Write-Log ("folder '{0}' rolling slice failed: {1} {2}" -f $folder.title, $rr.error, $rr.message) 'ERROR'
            }
        }
        if ($FreshPages -le 0 -and $RollPages -le 0) {
            $expr = $JsFavPage.Replace('__MEDIA_ID__', [string]$folder.id).Replace('__MAX_PAGES__', [string]$pages).Replace('__START_PAGE__', '1').Replace('__DELAY_MIN__', '1200').Replace('__DELAY_MAX__', '2000').Replace('__INCREMENTAL__', $(if ($FavIncremental) { 'true' } else { 'false' })).Replace('__KNOWN__', $knownJson)
            $timeout = 60000 + ($pages * 2500)
            $raw = Invoke-JsRetry -Port $Port -Expression $expr -TimeoutMs $timeout
            $res = $raw | ConvertFrom-Json
            if (-not $res.ok) {
                Write-Log ("folder '{0}' failed: {1} {2}" -f $folder.title, $res.error, $res.message) 'ERROR'
                continue
            }
            $items = @($res.list)
            $scanPages = [int]$res.pages
            $exhausted = [bool]$res.exhausted
            $stopped = [bool]$res.stopped
        }
        Write-Log ("  fetched {0} item(s) over {1} page(s){2}" -f $items.Count, $scanPages, $(if ($stopped) { ' (incremental stop: page already known)' } else { '' }))

        $newCount = 0
        $invCount = 0
        $newInvalid = 0
        $coverDir = Join-Path $DirCover ([string]$folder.id)
        if ($WithCover -and -not (Test-Path $coverDir)) { New-Item -ItemType Directory -Force -Path $coverDir | Out-Null }

        foreach ($it in $items) {
            $k = Get-FavKey $it
            $rec = $null
            if ($master.Contains($k)) { $rec = $master[$k] }
            if ($null -eq $rec) {
                $rec = [pscustomobject]@{
                    folder_id = [long]$folder.id; folder = [string]$folder.title
                    folders = @([string]$folder.title)
                    bvid = $it.bvid; aid = [int64]$it.aid; type = $it.type
                    title = $it.title; upper = $it.upper; upper_mid = [int64]$it.upper_mid
                    duration = $it.duration; pubtime = [int64]$it.pubtime; fav_time = [int64]$it.fav_time
                    attr = $it.attr; invalid = [bool]$it.invalid
                    first_seen = $now; last_seen = $now
                    invalid_since = $(if ($it.invalid) { $now } else { '' })
                    invalid_known = $false
                    intro = $it.intro; link = $it.link; cover = $it.cover
                    play = [int64]$it.play; danmaku = [int64]$it.danmaku; fav_count = [int64]$it.fav_count
                    stats_at = $now
                }
                $master[$k] = $rec
                $newCount++
            } else {
                # last_seen means "last seen healthy": a dead video answers every
                # scan, so advancing it would erase the only honest lower bound
                # on when the video disappeared. Bilibili reports no removal time.
                if (-not [bool]$it.invalid) { $rec.last_seen = $now }
                # Same video may sit in several folders; keep the union so a
                # per-folder query does not depend on scan order.
                $ftNew = [string]$folder.title
                $flNew = @($rec.folders)
                if (-not $flNew -or $flNew.Count -eq 0) {
                    $flNew = @([string]$rec.folder)
                    if (-not $rec.PSObject.Properties['folders']) {
                        $rec | Add-Member -NotePropertyName folders -NotePropertyValue @($flNew) -Force
                    }
                }
                if ($flNew -notcontains $ftNew) { $flNew += $ftNew; $rec.folders = @($flNew) }
                $rec.folder_id = [long]$folder.id
                $rec.folder = [string]$folder.title
                # Keep the last real title/cover: a dead video answers with a
                # generic "deleted" title and a placeholder image, so overwriting
                # them would erase the only data that still identifies what it was.
                if ($it.title -and -not $it.invalid) { $rec.title = $it.title }
                if ($it.upper) { $rec.upper = $it.upper }
                if ($it.cover -and -not $it.invalid) { $rec.cover = $it.cover }
                $rec.attr = $it.attr
                # Counters come for free in the same response; keep the record
                # current and let the heat snapshot below own the time series.
                foreach ($cntName in @('play', 'danmaku', 'fav_count')) {
                    $val = [int64]$it.$cntName
                    if ($rec.PSObject.Properties[$cntName]) { $rec.$cntName = $val }
                    else { $rec | Add-Member -NotePropertyName $cntName -NotePropertyValue $val -Force }
                }
                if ($rec.PSObject.Properties['stats_at']) { $rec.stats_at = $now }
                else { $rec | Add-Member -NotePropertyName stats_at -NotePropertyValue $now -Force }
                if ([bool]$it.invalid -and -not $rec.invalid) {
                    $rec.invalid = $true
                    $rec.invalid_since = $now
                    $newInvalid++
                    # The removal happened between the last healthy sighting and
                    # this scan. Trust that window only when the gap is shorter
                    # than a normal collection interval; otherwise the real time
                    # is unknown (a long pause, or a bulk first-time detection).
                    $known = $false
                    $ls = [string]$rec.last_seen
                    if ($ls) {
                        try { $known = (((Get-Date) - [datetime]$ls).TotalHours -le 48) } catch { }
                    }
                    if ($rec.PSObject.Properties['invalid_known']) { $rec.invalid_known = $known }
                    else { $rec | Add-Member -NotePropertyName invalid_known -NotePropertyValue $known -Force }
                } elseif (-not [bool]$it.invalid -and $rec.invalid) {
                    $rec.invalid = $false
                    $rec.invalid_since = ''
                    if ($rec.PSObject.Properties['invalid_known']) { $rec.invalid_known = $false }
                }
            }
            if ($rec.invalid) { $invCount++ }
        }
        # Detect items unfavourited since the last complete scan of this folder.
        # Only trust the diff when paging actually exhausted, otherwise a partial
        # fetch would mark live items as removed.
        if ($exhausted -and $RollPages -le 0 -and $FreshPages -le 0) {
            $seen = @{}
            foreach ($it in $items) { $seen[(Get-FavKey $it)] = $true }
            $removedCount = 0
            $ft = [string]$folder.title
            foreach ($k2 in @($master.Keys)) {
                $rec2 = $master[$k2]
                # Membership is per folder: leaving one folder is not "removed"
                # as long as the video is still in another one.
                $fl2 = @($rec2.folders)
                if (-not $fl2 -or $fl2.Count -eq 0) {
                    $fl2 = @([string]$rec2.folder)
                    # Rows written before the folders array existed have no
                    # membership list; fall back to their single folder_id.
                    if ([long]$rec2.folder_id -ne [long]$folder.id) { continue }
                } elseif ($fl2 -notcontains $ft -and [long]$rec2.folder_id -ne [long]$folder.id) {
                    continue
                }
                $hasProp = $rec2.PSObject.Properties.Name -contains 'removed_at'
                if ($seen.ContainsKey($k2)) {
                    if ($hasProp -and $rec2.removed_at) { $rec2.removed_at = '' }
                    continue
                }
                if (-not $rec2.PSObject.Properties['folders']) {
                    $rec2 | Add-Member -NotePropertyName folders -NotePropertyValue @($fl2) -Force
                }
                $left = @($fl2 | Where-Object { $_ -ne $ft })
                $rec2.folders = @($left)
                if ($left.Count -gt 0) { continue }
                if (-not $hasProp) {
                    $rec2 | Add-Member -NotePropertyName removed_at -NotePropertyValue $now -Force
                    $removedCount++
                } elseif (-not $rec2.removed_at) {
                    $rec2.removed_at = $now
                    $removedCount++
                }
            }
            if ($removedCount -gt 0) { Write-Log ("  {0} item(s) marked removed from this folder" -f $removedCount) }
        }

        $written = Write-FavMarkdown -Map $master -FolderTitle $folder.title -FolderId ([long]$folder.id)
        $totalNow = Write-FavMaster -Map $master
        $ck[$ckKey] = (Get-Date).ToString('o')
        if ($RollPages -gt 0 -and $rollNext -gt 0) { $ck['roll:' + [string]$folder.id] = [string]$rollNext }
        Write-FavCheckpoint -Map $ck
        Write-Log ("  saved: new={0} invalid={1} md-rows={2} master={3}" -f $newCount, $invCount, $written, $totalNow)
        $grandNew += $newCount
        $grandInv += $invCount
        $grandNewInvalid += $newInvalid
    }

    if ($WithCover) {
        $pending = New-Object System.Collections.ArrayList
        foreach ($rec in $master.Values) {
            if ($rec.invalid -or -not $rec.cover) { continue }
            $dir = Join-Path $DirCover ([string]$rec.folder_id)
            if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
            $fname = (Get-SafeFileName $(if ($rec.bvid) { $rec.bvid } else { 'av' + $rec.aid })) + '.jpg'
            $dest = Join-Path $dir $fname
            if (Test-Path $dest) { continue }
            [void]$pending.Add([pscustomobject]@{ url = [string]$rec.cover; dest = $dest })
        }
        Write-Log ("cover queue: {0} file(s) missing" -f $pending.Count)
        if ($pending.Count -gt 0) {
            $cr = Save-CoversBulk -Jobs $pending -Width $CoverWidth -Throttle 6
            Write-Log ("covers done: ok={0} fail={1}" -f $cr[0], $cr[1])
        }
    }

    $total = Write-FavMaster -Map $master
    Write-Log ("master written: {0} favorite(s) total, {1} new this run" -f $total, $grandNew)

    # Heat snapshot: the counters were free in the same response, so this adds
    # no request. Order = never sampled first, then oldest sample, so a capped
    # run rotates through the whole library instead of re-sampling the same N.
    if ($HeatOn) {
        $heatRows = New-Object System.Collections.ArrayList
        $lastDates = Get-HeatLastDates -Path $HeatFile
        $cands = @(@($master.Values) | Where-Object { $_.bvid -and -not $_.invalid } | ForEach-Object {
            $b = [string]$_.bvid
            $ld = ''
            if ($lastDates.ContainsKey($b)) { $ld = [string]$lastDates[$b] }
            [pscustomobject]@{ rec = $_; last = $ld }
        } | Sort-Object -Property @{ Expression = { $_.last } }, @{ Expression = { [int64]$_.rec.fav_time }; Descending = $true } |
            ForEach-Object { $_.rec })
        foreach ($r in $cands) {
            $vPlay = 0; $vDm = 0; $vFav = 0
            if ($r.PSObject.Properties['play']) { $vPlay = [int64]$r.play }
            if ($r.PSObject.Properties['danmaku']) { $vDm = [int64]$r.danmaku }
            if ($r.PSObject.Properties['fav_count']) { $vFav = [int64]$r.fav_count }
            [void]$heatRows.Add([pscustomobject]@{
                bvid = [string]$r.bvid; view = $vPlay; danmaku = $vDm; fav = $vFav; source = 'fav'
            })
        }
        $hr = Merge-HeatSnapshot -Path $HeatFile -Rows $heatRows -MaxRows $HeatMaxRows
        Write-Log ("heat: total={0} added={1} updated={2} skipped={3}" -f $hr.Total, $hr.Added, $hr.Updated, $hr.Skipped)
    }

    return [pscustomobject]@{ Total = $total; New = $grandNew; NewInvalid = $grandNewInvalid }
}

# ---------------------------------------------------------------- enrich

function Invoke-Enrich {
    # ---------------------------------------------------------------------------
    # Deliberately NOT going through the browser: view/detail is public data, so
    # a plain request works, costs no CDP round-trip, and can be tested without
    # logging in. Member-only videos simply fail and are retried next time.
    param([int]$Max = 300, [int]$DelayMs = 600)

    $empty = [pscustomobject]@{ Requested = 0; Ok = 0; Fail = 0; DetailFile = $DetailFile }
    if ($Max -le 0) { Write-Log 'enrich: skipped (EnrichMax <= 0)'; return $empty }

    $master = Read-FavMaster
    $cands = @(@($master.Values) | Where-Object { $_.bvid -and -not $_.invalid } | ForEach-Object {
        [pscustomobject]@{
            bvid     = [string]$_.bvid
            fav_time = [int64]$_.fav_time
            weight   = (Get-FolderWeight -Cfg $Cfg -Name ([string]$_.folder))
        }
    } | Where-Object { [int]$_.weight -gt 0 })
    if ($cands.Count -eq 0) { Write-Log 'enrich: no candidates (run a fav collection first)'; return $empty }

    $details = Read-DetailMap -Path $DetailFile
    $queue = @(Select-EnrichQueue -Candidates $cands -Details $details -Max $Max)
    if ($queue.Count -eq 0) { Write-Log 'enrich: queue empty'; return $empty }

    Write-Log ("enrich: {0} of {1} candidate(s) queued, {2} ms apart" -f $queue.Count, $cands.Count, $DelayMs)
    $ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/131.0 Safari/537.36'
    $hdr = @{ 'User-Agent' = $ua; 'Referer' = 'https://www.bilibili.com/' }
    $ok = 0
    $fail = 0
    $records = New-Object System.Collections.ArrayList
    $heatRows = New-Object System.Collections.ArrayList
    $i = 0

    foreach ($bvid in $queue) {
        $i++
        try {
            $uri = 'https://api.bilibili.com/x/web-interface/view/detail?bvid=' + $bvid
            $resp = Invoke-RestMethod -Uri $uri -Headers $hdr -TimeoutSec 20
            if ($resp.code -ne 0) {
                $fail++
                Write-Log ("  enrich {0}: api code {1}" -f $bvid, $resp.code) 'WARN'
            } else {
                $rec = Convert-DetailRecord -Data $resp.data -Bvid $bvid
                if ($null -eq $rec) {
                    $fail++
                    Write-Log ("  enrich {0}: unusable payload" -f $bvid) 'WARN'
                } else {
                    [void]$records.Add($rec)
                    [void]$heatRows.Add([pscustomobject]@{
                        bvid = $rec.bvid; view = $rec.view; danmaku = $rec.danmaku; fav = $rec.favorite
                        reply = $rec.reply; like = $rec.like; coin = $rec.coin; share = $rec.share
                        source = 'detail'
                    })
                    $ok++
                }
            }
        } catch {
            $fail++
            Write-Log ("  enrich {0}: {1}" -f $bvid, $_.Exception.Message) 'WARN'
        }
        if ($i -lt $queue.Count -and $DelayMs -gt 0) { Start-Sleep -Milliseconds $DelayMs }
    }

    if ($records.Count -gt 0) {
        $dm = Merge-DetailSnapshot -Path $DetailFile -Records $records
        Write-Log ("enrich details: total={0} added={1} updated={2}" -f $dm.Total, $dm.Added, $dm.Updated)
    }
    if ($HeatOn -and $heatRows.Count -gt 0) {
        $hr = Merge-HeatSnapshot -Path $HeatFile -Rows $heatRows -MaxRows $HeatMaxRows
        Write-Log ("enrich heat: added={0} updated={1}" -f $hr.Added, $hr.Updated)
    }
    return [pscustomobject]@{ Requested = $queue.Count; Ok = $ok; Fail = $fail; DetailFile = $DetailFile }
}

# ---------------------------------------------------------------- main

Write-Log ("=== start | mode={0} port={1} maxpages={2} ===" -f $(if ($Login) {'login'} elseif ($Status) {'status'} else {'collect'}), $Port, $MaxPages)

if (-not (Test-Path $EdgeExe)) { Write-Log "Edge not found at $EdgeExe" 'ERROR'; exit 2 }

# Distribution default: AllowLogin=false -> no collection run (it needs the login profile).
if (-not $script:LoginAllowed -and -not $Status) {
    Write-Log 'collection is disabled by config (AllowLogin=false); set AllowLogin=true in config.json to enable login-based collection.' 'WARN'
    exit 3
}

# Cheap preflight: when the machine has no usable route, every CDP attempt lands
# on a browser error page and the run dies without saying why. Wait here first.
if (-not $Login -and -not $Status) {
    $netWait = 180
    if ($Cfg -and $Cfg.NetWaitSec) { $netWait = [int]$Cfg.NetWaitSec }
    $null = Wait-NetworkReady -MaxSec $netWait -IntervalSec 15
}

$browser = $null
try {
    if ($Login) {
        if (-not $script:LoginAllowed) {
            Write-Log 'login is disabled by config (AllowLogin=false); set AllowLogin=true in config.json to sign in.' 'WARN'
            exit 3
        }
        Write-Log 'Opening a dedicated Edge window. Scan the QR code there to log in to Bilibili.'
        $browser = Start-Browser -Url $HomeUrl -Visible
        $null = Wait-CdpReady -Port $Port
        $ws = $null
        $deadline = (Get-Date).AddSeconds($LoginTimeoutSec)
        $ok = $false
        while ((Get-Date) -lt $deadline) {
            try {
                if (-not $ws -or $ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) {
                    if ($ws) { try { $ws.Dispose() } catch { } }
                    $ses = Connect-PageSession -Port $Port -Url $HomeUrl
                    $ws = $ses.Ws
                    Write-Log ("page ready: {0}" -f $ses.Href)
                }
                Start-Sleep -Seconds 3
                $raw = Invoke-Js -Ws $ws -Expression $JsLoginCheck -TimeoutMs 20000
                $st = $raw | ConvertFrom-Json
                if ($st.isLogin) {
                    Write-Log ("Login detected: mid={0} uname={1}" -f $st.mid, $st.uname)
                    $ok = $true
                    break
                }
                Write-Log ("still waiting for login (code={0}) ..." -f $st.code)
            }
            catch {
                Write-Log ("poll error: {0}" -f $_.Exception.Message) 'WARN'
                if ($ws) { try { $ws.Dispose() } catch { } }
                $ws = $null
                if (-not (Test-BrowserAlive -ProfileDir $ProfileDir)) {
                    Write-Log 'browser window is gone; relaunching it.' 'WARN'
                    $browser = Start-Browser -Url $HomeUrl -Visible
                    $null = Wait-CdpReady -Port $Port
                }
                Start-Sleep -Seconds 2
            }
        }
        if ($ws) { try { $ws.Dispose() } catch { } }
        if (-not $ok) { Write-Log 'Login not detected before timeout.' 'ERROR' }
        Stop-Browser -Port $Port -Proc $browser
        if ($ok) { exit 0 } else { exit 3 }
    }

    $browser = Start-Browser -Url $HomeUrl -Visible:$false
    $null = Wait-CdpReady -Port $Port

    if ($Probe) {
        # The URL is interpolated into a single-quoted JS string, so escape the
        # string metacharacters instead of pasting the raw value.
        $probeLiteral = $Probe.Replace('\', '\\').Replace("'", "\'").Replace("`r", '\r').Replace("`n", '\n')
        $expr = $JsProbe.Replace('__URL__', $probeLiteral).Replace('__LIMIT__', '3000')
        $raw = Invoke-JsRetry -Port $Port -Expression $expr -TimeoutMs 60000
        Write-Host $raw
        Write-Log ('probe: ' + $Probe + ' -> ' + $raw)
        Stop-Browser -Port $Port -Proc $browser
        exit 0
    }

    if ($Dynamic) {
        # Special-follow dynamics (t.bilibili.com feed), one compact jsonl per day.
        # The feed endpoint answers without a WBI signature from inside the page
        # (probed 2026-10-29: code 0), so this path needs no extra signing code.
        $dirDyn = Join-Path $DataRoot (Get-DirName $Cfg 'Dynamic' ([string][char]0x52a8 + [char]0x6001))
        if (-not (Test-Path $dirDyn)) { New-Item -ItemType Directory -Force -Path $dirDyn | Out-Null }
        $outFile = Join-Path $dirDyn ((Get-Date -Format 'yyyy-MM-dd') + '.jsonl')

        $special = @{}
        $followFile = Join-Path (Join-Path $DataRoot (Get-DirName $Cfg 'Follow' 'follows')) 'members.jsonl'
        if (Test-Path $followFile) {
            foreach ($line in [System.IO.File]::ReadLines($followFile, [System.Text.Encoding]::UTF8)) {
                if (-not $line.Trim()) { continue }
                try { $r = $line | ConvertFrom-Json } catch { continue }
                $isSpecial = ([string]$r.tag -eq ([string][char]0x7279 + [char]0x522b + [char]0x5173 + [char]0x6ce8))
                if (-not $isSpecial) { try { $isSpecial = ([int]$r.tagid -eq -10) } catch { } }
                if ($isSpecial) { $special[[string]$r.mid] = [string]$r.uname }
            }
        }
        Write-Log ('dynamic: ' + $special.Count + ' special-follow UP(s)')

        $js = @'
(async () => {
  const r = await fetch('__URL__', { credentials: 'include' });
  const j = await r.json();
  const d = (j && j.data) || {};
  const items = (d.items || []).map(function (it) {
    const a = (it.modules && it.modules.module_author) || {};
    const dy = (it.modules && it.modules.module_dynamic) || {};
    const mj = dy.major || {};
    let t = (dy.desc && dy.desc.text) || (mj.archive && mj.archive.title) || (mj.opus && mj.opus.title) || '';
    return { id: it.id_str, type: it.type, mid: a.mid, uname: a.name, ts: a.pub_ts,
             major_type: (mj.type || ''), additional_type: (dy.additional_type || ''),
             title: String(t || '').slice(0, 100) };
  });
  return JSON.stringify({ code: j.code, offset: d.offset || '', has_more: !!d.has_more, items: items });
})()
'@

        $base = 'https://api.bilibili.com/x/polymer/web-dynamic/v1/feed/all?features=itemOpusStyle&page=1'
        $offset = ''
        $rows = @()
        $pages = [Math]::Max(1, $DynamicPages)
        for ($p = 1; $p -le $pages; $p++) {
            $u = $base
            if ($offset) { $u = $u + '&offset=' + [uri]::EscapeDataString($offset) }
            $expr = $js.Replace('__URL__', $u.Replace('\', '\\').Replace("'", "\'"))
            $env2 = (Invoke-JsRetry -Port $Port -Expression $expr -TimeoutMs 60000) | ConvertFrom-Json
            if ([int]$env2.code -ne 0) { Write-Log ('dynamic page ' + $p + ' returned code ' + $env2.code) 'WARN'; break }
            foreach ($it in @($env2.items)) { if ($it) { $rows += $it } }
            Write-Log ('dynamic page ' + $p + ': ' + @($env2.items).Count + ' item(s), more=' + $env2.has_more)
            $offset = [string]$env2.offset
            if (-not $env2.has_more -or -not $offset) { break }
        }

        $seen = @{}
        if (Test-Path $outFile) {
            foreach ($l in [System.IO.File]::ReadLines($outFile, [System.Text.Encoding]::UTF8)) {
                if ($l -match '"id":"([^"]+)"') { $seen[$matches[1]] = 1 }
            }
        }
        $enc = New-Object System.Text.UTF8Encoding($false)
        $matched = @($rows | Where-Object { $special.ContainsKey([string]$_.mid) })
        $authors = @($rows | ForEach-Object { [string]$_.mid } | Sort-Object -Unique)
        $added = 0
        foreach ($it in $rows) {
            $mid = [string]$it.mid
            if (-not $mid -or -not $special.ContainsKey($mid)) { continue }
            $id = [string]$it.id
            if (-not $id -or $seen.ContainsKey($id)) { continue }
            $ts = 0
            try { $ts = [long]$it.ts } catch { }
            $when = if ($ts -gt 0) { ([datetimeoffset]::FromUnixTimeSeconds($ts)).LocalDateTime.ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
            $rec = [ordered]@{ id = $id; type = [string]$it.type; mid = $mid; uname = [string]$it.uname; pub_time = $when; ts = $ts; major_type = [string]$it.major_type; additional_type = [string]$it.additional_type; title = [string]$it.title; url = ('https://t.bilibili.com/' + $id) }
            [System.IO.File]::AppendAllText($outFile, (($rec | ConvertTo-Json -Compress) + "`r`n"), $enc)
            $seen[$id] = 1
            $added++
        }
        Write-Log ('dynamic: ' + $rows.Count + ' fetched from ' + $authors.Count + ' author(s), ' + $matched.Count + ' from special-follow, ' + $added + ' new, file=' + $outFile)
        Stop-Browser -Port $Port -Proc $browser
        exit 0
    }

    if ($Collections) {
        if ($CollectionDetails) {
            Write-Log ('collections: -Collections and -CollectionDetails are mutually exclusive; run them one at a time') 'ERROR'
            Stop-Browser -Port $Port -Proc $browser
            exit 2
        }
        # "My followed collections / folders" (x/v3/fav/folder/collected/list).
        # READ-ONLY: GET requests only; nothing is changed on Bilibili.
        # Snapshot: <DataRoot>\<collections dir>\collected.jsonl (one row per item)
        # Run log : <DataRoot>\<collections dir>\runs.jsonl (append only)
        # The snapshot is replaced ONLY when every page was read, has_more is
        # false, and count is PRESENT as a non-negative integer EQUAL to the
        # number of distinct rows fetched; otherwise the previous snapshot
        # stays untouched and the run is logged as ok=false (exit 4).
        $encC = New-Object System.Text.UTF8Encoding($false)
        $dirCol = Join-Path $DataRoot (Get-DirName $Cfg 'Collections' ([string][char]0x5408 + [char]0x96c6))
        if (-not (Test-Path $dirCol)) { New-Item -ItemType Directory -Force -Path $dirCol | Out-Null }
        $snapFile = Join-Path $dirCol 'collected.jsonl'
        $runsFile = Join-Path $dirCol 'runs.jsonl'
        $swCol = [System.Diagnostics.Stopwatch]::StartNew()
        $nowIso = [DateTimeOffset]::Now.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture)

        $navJs = "(async () => { const r = await fetch('https://api.bilibili.com/x/web-interface/nav', { credentials: 'include' }); const j = await r.json(); const d = (j && j.data) || {}; return JSON.stringify({ code: j.code, isLogin: !!d.isLogin, mid: d.mid ? String(d.mid) : '' }); })()"
        $navEnv = (Invoke-JsRetry -Port $Port -Expression $navJs -TimeoutMs 60000) | ConvertFrom-Json
        if ([int]$navEnv.code -ne 0 -or -not $navEnv.isLogin -or -not $navEnv.mid) {
            Write-Log ('collections: not logged in or nav failed (code ' + $navEnv.code + '); snapshot untouched') 'ERROR'
            Stop-Browser -Port $Port -Proc $browser
            exit 3
        }
        $selfMid = [string]$navEnv.mid

        $jsCol = @'
(async () => {
  const r = await fetch('__URL__', { credentials: 'include' });
  let j = null;
  try { j = await r.json(); } catch (e) { return JSON.stringify({ code: -1, message: 'non-json response', has_more: false, count: null, list: [] }); }
  const d = (j && j.data) || {};
  const list = (d.list || []).map(function (it) {
    const up = it.upper || {};
    const n = function (v) { const x = Number(v); return isFinite(x) ? x : 0; };
    return {
      id: String(it.id), fid: String(it.fid == null ? '' : it.fid), mid: String(it.mid == null ? '' : it.mid),
      type: n(it.type), attr: n(it.attr), attr_desc: String(it.attr_desc || ''),
      title: String(it.title || ''), upper_mid: String(up.mid == null ? '' : up.mid), upper_name: String(up.name || ''),
      cover: String(it.cover || ''), intro: String(it.intro || ''), link: String(it.link || ''), bvid: String(it.bvid || ''),
      ctime: n(it.ctime), mtime: n(it.mtime), state: n(it.state),
      fav_state: n(it.fav_state), media_count: n(it.media_count), view_count: n(it.view_count),
      vt: n(it.vt), is_top: n(it.is_top), recent_fav: n(it.recent_fav),
      play_switch: n(it.play_switch), cover_type: n(it.cover_type),
      is_kid_playlist: !!it.is_kid_playlist
    };
  });
  return JSON.stringify({ code: j.code, message: j.message || '', has_more: !!d.has_more, count: (d.count === undefined || d.count === null) ? null : Number(d.count), list: list });
})()
'@

        $colRows = @()
        $colById = @{}
        $colRespCount = $null
        $colHasMore = $true
        $colCode = 0
        $colPages = 0
        $maxP = [Math]::Max(1, $CollectedMaxPages)
        for ($pn = 1; $pn -le $maxP; $pn++) {
            if ($pn -gt 1 -and $CollectedDelayMs -gt 0) { Start-Sleep -Milliseconds $CollectedDelayMs }
            $u = 'https://api.bilibili.com/x/v3/fav/folder/collected/list?up_mid=' + [uri]::EscapeDataString($selfMid) + '&pn=' + $pn + '&ps=20&platform=web'
            $expr = $jsCol.Replace('__URL__', $u.Replace('\', '\\').Replace("'", "\'"))
            $envC = $null
            try { $envC = (Invoke-JsRetry -Port $Port -Expression $expr -TimeoutMs 60000) | ConvertFrom-Json }
            catch { Write-Log ('collections page ' + $pn + ' failed: ' + $_.Exception.Message) 'WARN'; $colCode = -1; break }
            $colCode = [int]$envC.code
            if ($colCode -ne 0) { Write-Log ('collections page ' + $pn + ' returned code ' + $colCode + ' ' + [string]$envC.message) 'WARN'; break }
            $colPages = $pn
            if ($null -ne $envC.count) { $parsedCount = 0; if ([int]::TryParse([string]$envC.count, [ref]$parsedCount)) { $colRespCount = $parsedCount } }
            $items = @($envC.list)
            foreach ($it in $items) {
                if (-not $it) { continue }
                $idC = [string]$it.id
                if (-not $idC) { continue }
                if (-not $colById.ContainsKey($idC)) { $colById[$idC] = $colRows.Count; $colRows += $it }
            }
            $colHasMore = [bool]$envC.has_more
            Write-Log ('collections page ' + $pn + ': ' + $items.Count + ' item(s), total so far ' + $colRows.Count + ', has_more=' + $colHasMore)
            if (-not $colHasMore -or $items.Count -eq 0) { break }
        }

        # A snapshot is complete ONLY when every page succeeded, has_more is
        # false, and the API reported a non-negative count equal to the number
        # of distinct rows fetched. A missing/non-numeric count is NOT trusted:
        # an empty page list with count=null must never wipe the old snapshot.
        $countOk = ($null -ne $colRespCount) -and ($colRespCount -ge 0) -and ($colRows.Count -eq $colRespCount)
        $complete = ($colCode -eq 0) -and (-not $colHasMore) -and ($colPages -ge 1) -and $countOk
        if (-not $complete) {
            $runFail = [ordered]@{ run_at = $nowIso; mode = 'collections'; ok = $false; code = $colCode; pages = $colPages; fetched = $colRows.Count; api_count = $colRespCount; has_more = $colHasMore; duration_ms = [long]$swCol.ElapsedMilliseconds }
            try { [System.IO.File]::AppendAllText($runsFile, (($runFail | ConvertTo-Json -Compress) + "`r`n"), $encC) } catch { }
            Write-Log ('collections: incomplete snapshot ignored (code=' + $colCode + ' pages=' + $colPages + ' fetched=' + $colRows.Count + ' api_count=' + [string]$colRespCount + ' has_more=' + $colHasMore + ')') 'ERROR'
            Stop-Browser -Port $Port -Proc $browser
            exit 4
        }

        # First-seen bookkeeping: keep the earliest first_seen_at we ever wrote.
        $prevFirst = @{}
        $prevIds = @{}
        if (Test-Path -LiteralPath $snapFile) {
            foreach ($l in [System.IO.File]::ReadLines($snapFile, [System.Text.Encoding]::UTF8)) {
                if (-not $l.Trim()) { continue }
                try { $o = $l | ConvertFrom-Json } catch { continue }
                $idP = [string]$o.id
                if ($idP) { $prevIds[$idP] = 1; if ($o.first_seen_at) { $prevFirst[$idP] = [string]$o.first_seen_at } }
            }
        }

        $sbCol = New-Object System.Text.StringBuilder
        $newCount = 0
        $t21 = 0
        foreach ($it in $colRows) {
            $idC = [string]$it.id
            $first = $nowIso
            if ($prevFirst.ContainsKey($idC)) { $first = $prevFirst[$idC] } else { $newCount++ }
            if ([int]$it.type -eq 21) { $t21++ }
            $rec = [ordered]@{
                id = $idC; fid = [string]$it.fid; mid = [string]$it.mid; type = [int]$it.type; attr = [int]$it.attr; attr_desc = [string]$it.attr_desc
                state = [int]$it.state; title = [string]$it.title; upper_mid = [string]$it.upper_mid; upper_name = [string]$it.upper_name
                cover = [string]$it.cover; intro = [string]$it.intro; link = [string]$it.link; bvid = [string]$it.bvid
                ctime = [long]$it.ctime; mtime = [long]$it.mtime; fav_state = [int]$it.fav_state; media_count = [int]$it.media_count
                view_count = [long]$it.view_count; vt = [int]$it.vt; is_top = [int]$it.is_top; recent_fav = [int]$it.recent_fav
                play_switch = [int]$it.play_switch; cover_type = [int]$it.cover_type; is_kid_playlist = [bool]$it.is_kid_playlist
                first_seen_at = $first; last_seen_at = $nowIso
            }
            [void]$sbCol.Append(($rec | ConvertTo-Json -Compress -Depth 4)).Append("`r`n")
        }
        $dropped = 0
        foreach ($k in $prevIds.Keys) { if (-not $colById.ContainsKey([string]$k)) { $dropped++ } }

        $tmpCol = Join-Path $dirCol ('.collected-' + [guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [System.IO.File]::WriteAllText($tmpCol, $sbCol.ToString(), $encC)
            if ([System.IO.File]::Exists($snapFile)) { [System.IO.File]::Replace($tmpCol, $snapFile, [NullString]::Value) }
            else { [System.IO.File]::Move($tmpCol, $snapFile) }
        } catch {
            try { if ([System.IO.File]::Exists($tmpCol)) { [System.IO.File]::Delete($tmpCol) } } catch { }
            throw
        }
        $runOk = [ordered]@{ run_at = $nowIso; mode = 'collections'; ok = $true; code = $colCode; pages = $colPages; fetched = $colRows.Count; api_count = $colRespCount; has_more = $colHasMore; new = $newCount; dropped = $dropped; type21 = $t21; duration_ms = [long]$swCol.ElapsedMilliseconds }
        try { [System.IO.File]::AppendAllText($runsFile, (($runOk | ConvertTo-Json -Compress) + "`r`n"), $encC) } catch { }
        Write-Log ('collections: ' + $colRows.Count + ' followed item(s), type21=' + $t21 + ', new=' + $newCount + ', dropped=' + $dropped + ' -> ' + $snapFile)
        Stop-Browser -Port $Port -Proc $browser
        exit 0
    }

    if ($CollectionDetails) {
        # Per-season detail snapshots for followed UGC seasons (type 21) listed in
        # collected.jsonl: x/space/fav/season/list?season_id=<id>&pn=N&ps=20
        # Output: <DataRoot>\<collections dir>\<season_id>.jsonl
        #   line 1 : {"kind":"season", ...info..., "code":0, "observed_at":...}
        #   line 2+: {"kind":"media", ...}
        # An API refusal (non-zero code, e.g. -404 for an invalid season) is
        # stored as a one-line season record carrying that code so the audit
        # preset can flag it; a network error writes nothing (old file kept).
        # Seasons whose detail file is younger than 18h are skipped unless
        # -CollectionDetailForce is given, so an interrupted run can resume.
        $encC = New-Object System.Text.UTF8Encoding($false)
        $dirCol = Join-Path $DataRoot (Get-DirName $Cfg 'Collections' ([string][char]0x5408 + [char]0x96c6))
        if (-not (Test-Path $dirCol)) { New-Item -ItemType Directory -Force -Path $dirCol | Out-Null }
        $snapFile = Join-Path $dirCol 'collected.jsonl'
        $runsFile = Join-Path $dirCol 'runs.jsonl'
        if (-not (Test-Path -LiteralPath $snapFile)) {
            Write-Log ('collections details: snapshot not found: ' + $snapFile) 'ERROR'
            Stop-Browser -Port $Port -Proc $browser
            exit 2
        }
        $allTargets = @()
        foreach ($l in [System.IO.File]::ReadLines($snapFile, [System.Text.Encoding]::UTF8)) {
            if (-not $l.Trim()) { continue }
            try { $o = $l | ConvertFrom-Json } catch { continue }
            if ([int]$o.type -eq 21 -and [string]$o.id) { $allTargets += $o }
        }
        Write-Log ('collections details: ' + $allTargets.Count + ' type-21 season(s) in snapshot, max per run=' + $CollectionDetailMax + ' (0=all), fresh(<18h) skipped first, then first N work items taken')

        $jsSeason = @'
(async () => {
  const r = await fetch('__URL__', { credentials: 'include' });
  let j = null;
  try { j = await r.json(); } catch (e) { return JSON.stringify({ code: -1, message: 'non-json response', medias: [] }); }
  const d = (j && j.data) || {};
  const inf = d.info || {};
  const iu = inf.upper || {};
  const n = function (v) { const x = Number(v); return isFinite(x) ? x : 0; };
  const medias = (d.medias || []).map(function (m) {
    const up = m.upper || {};
    const ci = m.cnt_info || {};
    return { id: String(m.id == null ? '' : m.id), type: n(m.type), title: String(m.title || ''), cover: String(m.cover || ''),
      bvid: String(m.bvid || ''), ctime: n(m.ctime), pubtime: n(m.pubtime), duration: n(m.duration),
      upper_mid: String(up.mid == null ? '' : up.mid), upper_name: String(up.name || ''),
      play: n(ci.play), danmaku: n(ci.danmaku), collect: n(ci.collect), vt: n(m.vt), is_self_view: !!m.is_self_view };
  });
  return JSON.stringify({ code: j.code, message: j.message || '', info: { id: String(inf.id == null ? '' : inf.id), title: String(inf.title || ''), season_type: n(inf.season_type), upper_mid: String(iu.mid == null ? '' : iu.mid), upper_name: String(iu.name || ''), cover: String(inf.cover || ''), media_count: (inf.media_count === undefined || inf.media_count === null || inf.media_count === '' || !isFinite(Number(inf.media_count))) ? null : Number(inf.media_count), ctime: n(inf.ctime), mtime: n(inf.mtime), description: String(inf.description || '') }, medias: medias });
})()
'@

        $swD = [System.Diagnostics.Stopwatch]::StartNew()
        $startedIso = [DateTimeOffset]::Now.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture)
        $done = 0; $invalidated = 0; $skipped = 0; $failed = 0; $mismatch = 0; $attempted = 0
        for ($di = 0; $di -lt $allTargets.Count; $di++) {
            $t = $allTargets[$di]
            $sid = [string]$t.id
            $file = Join-Path $dirCol ($sid + '.jsonl')
            if (-not $CollectionDetailForce -and (Test-Path -LiteralPath $file)) {
                $ageH = ((Get-Date) - (Get-Item -LiteralPath $file).LastWriteTime).TotalHours
                if ($ageH -lt 18) { $skipped++; continue }
            }
            # -CollectionDetailMax counts seasons actually attempted in THIS run
            # (fresh ones skipped above do not consume the budget).
            if ($CollectionDetailMax -gt 0 -and $attempted -ge $CollectionDetailMax) { break }
            if ($attempted -gt 0 -and $CollectionDetailDelayMs -gt 0) { Start-Sleep -Milliseconds $CollectionDetailDelayMs }
            $attempted++
            $obs = [DateTimeOffset]::Now.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture)
            $firstEnv = $null
            $netErr = ''
            $failCode = 0
            $failMsg = ''
            $info = $null
            $medias = New-Object System.Collections.ArrayList
            $pagesDone = 0
            $total = $null
            $truncated = $false
            $p = 1
            while ($true) {
                $u = 'https://api.bilibili.com/x/space/fav/season/list?season_id=' + [uri]::EscapeDataString($sid) + '&pn=' + $p + '&ps=20'
                $expr = $jsSeason.Replace('__URL__', $u.Replace('\', '\\').Replace("'", "\'"))
                $envS = $null
                try { $envS = (Invoke-JsRetry -Port $Port -Expression $expr -TimeoutMs 60000) | ConvertFrom-Json }
                catch { $netErr = $_.Exception.Message; break }
                if ($p -eq 1) { $firstEnv = $envS }
                if ([int]$envS.code -ne 0) { $failCode = [int]$envS.code; $failMsg = [string]$envS.message; break }
                if ($p -eq 1) {
                    $info = $envS.info
                    if ($info -and $null -ne $info.media_count) { $pTmp = 0; if ([int]::TryParse([string]$info.media_count, [ref]$pTmp)) { $total = $pTmp } }
                }
                $md = @($envS.medias)
                foreach ($m in $md) { if ($m) { [void]$medias.Add($m) } }
                $pagesDone = $p
                if ($md.Count -lt 20) { break }
                if ($null -ne $total -and $medias.Count -ge $total) { break }
                if ($p -ge 60) { $truncated = $true; break }
                $p++
                if ($CollectionDetailDelayMs -gt 0) { Start-Sleep -Milliseconds $CollectionDetailDelayMs }
            }

            if ($netErr) {
                $failed++
                Write-Log ('collections detail ' + $sid + ': network error: ' + $netErr) 'WARN'
                continue
            }
            # Only permanent refusals are recorded as a one-line status record.
            # Rate limits / auth errors (-412, -799, -101 ...) are transient:
            # keep any previous snapshot and report the run as partial (exit 4).
            $isRefusal = $false
            foreach ($rc in @(-404, -400, 62002, 62004, 62006)) { if ($failCode -eq $rc) { $isRefusal = $true } }
            if ($failCode -ne 0 -and -not $isRefusal) {
                $failed++
                Write-Log ('collections detail ' + $sid + ': transient API code ' + $failCode + ' ' + $failMsg) 'WARN'
                continue
            }
            if ($failCode -ne 0) {
                $statusRec = [ordered]@{ kind = 'season'; id = $sid; title = [string]$t.title; season_type = 0; upper_mid = [string]$t.upper_mid; upper_name = [string]$t.upper_name; cover = ''; media_count = [int]$t.media_count; ctime = 0; mtime = 0; description = ''; code = $failCode; message = $failMsg; observed_at = $obs; pages = 0; fetched = 0 }
                $tmpD = Join-Path $dirCol ('.' + $sid + '-' + [guid]::NewGuid().ToString('N') + '.tmp')
                try {
                    [System.IO.File]::WriteAllText($tmpD, (($statusRec | ConvertTo-Json -Compress -Depth 4) + "`r`n"), $encC)
                    if ([System.IO.File]::Exists($file)) { [System.IO.File]::Replace($tmpD, $file, [NullString]::Value) } else { [System.IO.File]::Move($tmpD, $file) }
                } catch { try { if ([System.IO.File]::Exists($tmpD)) { [System.IO.File]::Delete($tmpD) } } catch { } ; $failed++; continue }
                $invalidated++
                Write-Log ('collections detail ' + $sid + ': API code ' + $failCode + ' ' + $failMsg) 'WARN'
                continue
            }
            if ($null -eq $info) { $failed++; continue }

            # Completeness gate: never persist a short/truncated detail page
            # chain as code 0 success. The declared info.media_count must be a
            # non-negative integer and exactly equal the number of media rows
            # fetched, and the 60-page safety cap must not have been hit.
            $declaredCount = $null
            if ($null -ne $info.media_count) { $tmpDecl = 0; if ([int]::TryParse([string]$info.media_count, [ref]$tmpDecl)) { $declaredCount = $tmpDecl } }
            if ($truncated -or $null -eq $declaredCount -or $declaredCount -lt 0 -or $medias.Count -ne $declaredCount) {
                $declTxt = 'missing'
                if ($null -ne $declaredCount) { $declTxt = [string]$declaredCount }
                $failed++
                Write-Log ('collections detail ' + $sid + ': incomplete detail NOT saved (fetched=' + $medias.Count + ' declared=' + $declTxt + ' truncated=' + $truncated + '); previous file kept') 'WARN'
                continue
            }

            $seasonRec = [ordered]@{ kind = 'season'; id = $sid; title = [string]$info.title; season_type = [int]$info.season_type; upper_mid = [string]$info.upper_mid; upper_name = [string]$info.upper_name; cover = [string]$info.cover; media_count = [int]$info.media_count; ctime = [long]$info.ctime; mtime = [long]$info.mtime; description = [string]$info.description; code = 0; message = ''; observed_at = $obs; pages = $pagesDone; fetched = $medias.Count }
            $sbD = New-Object System.Text.StringBuilder
            [void]$sbD.Append(($seasonRec | ConvertTo-Json -Compress -Depth 4)).Append("`r`n")
            $mi = 0
            foreach ($m in $medias) {
                $mrec = [ordered]@{ kind = 'media'; season_id = $sid; index = $mi; id = [string]$m.id; type = [int]$m.type; title = [string]$m.title; cover = [string]$m.cover; bvid = [string]$m.bvid; ctime = [long]$m.ctime; pubtime = [long]$m.pubtime; duration = [long]$m.duration; upper_mid = [string]$m.upper_mid; upper_name = [string]$m.upper_name; play = [long]$m.play; danmaku = [long]$m.danmaku; collect = [long]$m.collect; vt = [int]$m.vt }
                [void]$sbD.Append(($mrec | ConvertTo-Json -Compress -Depth 4)).Append("`r`n")
                $mi++
            }
            $tmpD = Join-Path $dirCol ('.' + $sid + '-' + [guid]::NewGuid().ToString('N') + '.tmp')
            try {
                [System.IO.File]::WriteAllText($tmpD, $sbD.ToString(), $encC)
                if ([System.IO.File]::Exists($file)) { [System.IO.File]::Replace($tmpD, $file, [NullString]::Value) } else { [System.IO.File]::Move($tmpD, $file) }
            } catch { try { if ([System.IO.File]::Exists($tmpD)) { [System.IO.File]::Delete($tmpD) } } catch { } ; $failed++; continue }
            $done++
            if ($medias.Count -ne [int]$info.media_count) {
                $mismatch++
                Write-Log ('collections detail ' + $sid + ': fetched ' + $medias.Count + ' media(s) but info.media_count=' + [int]$info.media_count) 'WARN'
            }
            if (($done % 20) -eq 0) { Write-Log ('collections details: done=' + $done + ' invalidated=' + $invalidated + ' skipped=' + $skipped + ' failed=' + $failed + ' elapsed=' + [int]$swD.Elapsed.TotalSeconds + 's') }
        }
        $finishedIso = [DateTimeOffset]::Now.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture)
        $runD = [ordered]@{ run_at = $finishedIso; mode = 'collection-details'; ok = ($failed -eq 0); started_at = $startedIso; target = $allTargets.Count; max_per_run = $CollectionDetailMax; attempted = $attempted; done = $done; invalidated = $invalidated; skipped = $skipped; failed = $failed; count_mismatch = $mismatch; duration_ms = [long]$swD.ElapsedMilliseconds }
        try { [System.IO.File]::AppendAllText($runsFile, (($runD | ConvertTo-Json -Compress) + "`r`n"), $encC) } catch { }
        Write-Log ('collections details: done=' + $done + ' invalidated=' + $invalidated + ' skipped=' + $skipped + ' failed=' + $failed + ' mismatch=' + $mismatch + ' -> ' + $dirCol)
        Stop-Browser -Port $Port -Proc $browser
        if ($failed -gt 0) { exit 4 }
        exit 0
    }

    if ($UpDynamics) {
        # Per-UP dynamics backfill (T3 / P5 seat check). READ-ONLY GET on
        # x/polymer/web-dynamic/v1/feed/space?host_mid=<mid> (no WBI needed).
        # Snapshot: <Dynamic>\<per-UP dir, the CJK chars U+6309 'UP'>\<mid>.json (one per UP, atomically replaced):
        #   { schema, mid, uname, is_special, checked_at, ok, code, message, error,
        #     pages_fetched, has_more, fetched_count, last_dynamic_at, last_dynamic_ts,
        #     last_dynamic_title, last_dynamic_id, recent_dynamics[] }
        # New items are merged (dedupe by id against all *.jsonl in the Dynamic dir) into
        # <Dynamic>\YYYY-MM-DD.jsonl with the same row shape as -Dynamic.
        # Throttle: -UpDynDelayMs between requests, a -UpDynCoolSec pause after every
        # -UpDynCoolEvery attempted UPs, and a pause on blocked codes; after
        # -UpDynAbortAfter consecutive blocked responses the run aborts and the
        # remaining UPs get an explicit error snapshot (never silently dropped).
        if ($Collections -or $CollectionDetails) { Write-Log 'up-dynamics: -UpDynamics cannot be combined with -Collections/-CollectionDetails' 'ERROR'; Stop-Browser -Port $Port -Proc $browser; exit 2 }
        $encU = New-Object System.Text.UTF8Encoding($false)
        $dirDynU = Join-Path $DataRoot (Get-DirName $Cfg 'Dynamic' ([string][char]0x52a8 + [char]0x6001))
        $dirBy = Join-Path $dirDynU ([string][char]0x6309 + 'UP')
        if (-not (Test-Path $dirBy)) { New-Item -ItemType Directory -Force -Path $dirBy | Out-Null }
        $followFile = Join-Path (Join-Path $DataRoot (Get-DirName $Cfg 'Follow' 'follows')) 'members.jsonl'
        $spTag = ([string]([char]0x7279)) + ([string]([char]0x522b)) + ([string]([char]0x5173)) + ([string]([char]0x6ce8))

        $targetsU = @(Get-UpDynTargets -FollowFile $followFile -All:$UpDynAll -Max $UpDynMax)
        if ($targetsU.Count -eq 0) { Write-Log 'up-dynamics: no targets (members.jsonl missing or no special-follow members)' 'ERROR'; Stop-Browser -Port $Port -Proc $browser; exit 2 }
        Write-Log ('up-dynamics: ' + $targetsU.Count + ' UP(s) to check (all=' + [bool]$UpDynAll + ', pages=' + $UpDynPages + ', delay=' + $UpDynDelayMs + 'ms, cool every ' + $UpDynCoolEvery + ' -> ' + $UpDynCoolSec + 's, abort after ' + $UpDynAbortAfter + ' blocked)')

        $jsUp = @'
(async () => {
  const r = await fetch('__URL__', { credentials: 'include' });
  let j = null;
  try { j = await r.json(); } catch (e) { return JSON.stringify({ code: -1, message: 'non-json response', offset: '', has_more: false, items: [] }); }
  const d = (j && j.data) || {};
  const items = (d.items || []).map(function (it) {
    const a = (it.modules && it.modules.module_author) || {};
    const dy = (it.modules && it.modules.module_dynamic) || {};
    const mj = dy.major || {};
    let t = (dy.desc && dy.desc.text) || (mj.archive && mj.archive.title) || (mj.opus && mj.opus.title) || '';
    return { id: it.id_str, type: it.type, mid: a.mid, uname: a.name, ts: a.pub_ts,
             major_type: (mj.type || ''), additional_type: (dy.additional_type || ''),
             title: String(t || '').slice(0, 100) };
  });
  return JSON.stringify({ code: j.code, message: j.message || '', offset: d.offset || '', has_more: !!d.has_more, items: items });
})()
'@

        $seenDyn = @{}
        foreach ($dfile in @(Get-ChildItem -LiteralPath $dirDynU -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)) {
            foreach ($dl in [System.IO.File]::ReadLines($dfile.FullName, [System.Text.Encoding]::UTF8)) {
                if ($dl -match '"id":"([^"]+)"') { $seenDyn[$matches[1]] = 1 }
            }
        }

        $blockedCodes = @(-412, -799, -509, -352, -101)
        $upOk = 0; $upErr = 0; $upNew = 0; $upApiOk = 0; $blockedRun = 0; $lastBlockCode = 0; $aborted = $false; $abortReason = ''; $attemptedU = 0
        $dayFileU = Join-Path $dirDynU ((Get-Date -Format 'yyyy-MM-dd') + '.jsonl')
        for ($ui = 0; $ui -lt $targetsU.Count; $ui++) {
            $tu = $targetsU[$ui]
            $midU = [string]$tu.mid
            if ($attemptedU -gt 0 -and $UpDynDelayMs -gt 0) { Start-Sleep -Milliseconds $UpDynDelayMs }
            if ($UpDynCoolEvery -gt 0 -and $attemptedU -gt 0 -and ($attemptedU % $UpDynCoolEvery) -eq 0 -and $UpDynCoolSec -gt 0) {
                Write-Log ('up-dynamics: cooldown ' + $UpDynCoolSec + 's after ' + $attemptedU + ' UP(s)')
                Start-Sleep -Seconds $UpDynCoolSec
            }
            $attemptedU++
            $checkedIso = [DateTimeOffset]::Now.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture)
            $offsetU = ''; $pagesU = 0; $hasMoreU = $false; $codeU = 0; $msgU = ''; $errU = ''
            $itemsU = New-Object System.Collections.ArrayList
            for ($pu = 1; $pu -le [Math]::Max(1, $UpDynPages); $pu++) {
                if ($pu -gt 1 -and $UpDynDelayMs -gt 0) { Start-Sleep -Milliseconds $UpDynDelayMs }
                $uU = 'https://api.bilibili.com/x/polymer/web-dynamic/v1/feed/space?host_mid=' + [uri]::EscapeDataString($midU)
                if ($offsetU) { $uU = $uU + '&offset=' + [uri]::EscapeDataString($offsetU) }
                $exprU = $jsUp.Replace('__URL__', $uU.Replace('\', '\\').Replace("'", "\'"))
                $envU = $null
                try { $envU = (Invoke-JsRetry -Port $Port -Expression $exprU -TimeoutMs 60000 -PageUrl $HomeUrl) | ConvertFrom-Json }
                catch { $errU = 'request failed: ' + $_.Exception.Message; $codeU = -1; break }
                $codeU = [int]$envU.code; $msgU = [string]$envU.message
                if ($codeU -ne 0) { $errU = 'API code ' + $codeU + ' ' + $msgU; break }
                $pagesU++
                foreach ($itU in @($envU.items)) { if ($itU) { [void]$itemsU.Add($itU) } }
                $offsetU = [string]$envU.offset
                $hasMoreU = [bool]$envU.has_more
                if (-not $hasMoreU -or -not $offsetU) { break }
            }
            $okU = ($errU -eq '' -and $pagesU -ge 1)
            $apiOkU = $okU
            $persistOkU = $true

            $uniq = @{}
            foreach ($itU in $itemsU) { $idU = [string]$itU.id; if ($idU -and -not $uniq.ContainsKey($idU)) { $uniq[$idU] = $itU } }
            $sortedU = @($uniq.Values | Sort-Object -Property @{ Expression = { [long]$_.ts }; Descending = $true }, @{ Expression = { [string]$_.id }; Descending = $false })
            $recentU = @()
            foreach ($itU in ($sortedU | Select-Object -First ([Math]::Max(1, $UpDynKeep)))) {
                $tsX = 0L; try { $tsX = [long]$itU.ts } catch { }
                $recentU += [ordered]@{ id = [string]$itU.id; type = [string]$itU.type; ts = $tsX; title = [string]$itU.title; major_type = [string]$itU.major_type; additional_type = [string]$itU.additional_type }
            }
            $lastTsU = 0L; $lastAtU = $null; $lastTitleU = ''; $lastIdU = ''
            if ($okU -and $sortedU.Count -gt 0) {
                $fU = $sortedU[0]; try { $lastTsU = [long]$fU.ts } catch { }
                if ($lastTsU -gt 0) { $lastAtU = [DateTimeOffset]::FromUnixTimeSeconds($lastTsU).ToOffset([TimeSpan]::FromHours(8)).ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture) }
                $lastTitleU = [string]$fU.title; $lastIdU = [string]$fU.id
            }

            $sbNewU = New-Object System.Text.StringBuilder
            $newThisU = 0
            $newIdsU = New-Object System.Collections.ArrayList
            if ($okU) {
                foreach ($itU in $sortedU) {
                    $idU = [string]$itU.id
                    if (-not $idU -or $seenDyn.ContainsKey($idU)) { continue }
                    $tsX = 0L; try { $tsX = [long]$itU.ts } catch { }
                    $whenU = ''
                    if ($tsX -gt 0) { $whenU = [DateTimeOffset]::FromUnixTimeSeconds($tsX).ToOffset([TimeSpan]::FromHours(8)).ToString('yyyy-MM-dd HH:mm:ss', [System.Globalization.CultureInfo]::InvariantCulture) }
                    $rowU = [ordered]@{ id = $idU; type = [string]$itU.type; mid = [string]$itU.mid; uname = [string]$itU.uname; pub_time = $whenU; ts = $tsX; major_type = [string]$itU.major_type; additional_type = [string]$itU.additional_type; title = [string]$itU.title; url = ('https://t.bilibili.com/' + $idU) }
                    [void]$sbNewU.Append((($rowU | ConvertTo-Json -Compress) + "`r`n"))
                    [void]$newIdsU.Add($idU); $newThisU++
                }
                if ($sbNewU.Length -gt 0) {
                    try {
                        Write-UpDynRows -Path $dayFileU -Text $sbNewU.ToString() -Encoding $encU
                        foreach ($idX in $newIdsU) { $seenDyn[[string]$idX] = 1 }
                        $upNew += $newThisU
                    } catch {
                        # Persistence failed: these rows are NOT in the archive. Do not
                        # count them as new, do not mark ids as seen, and fail this UP's
                        # check (snapshot ok=false with no last-dynamic fields).
                        $persistOkU = $false
                        $okU = $false
                        $errU = 'archive append failed: ' + $_.Exception.Message
                        $newThisU = 0
                        $lastTsU = 0L; $lastAtU = $null; $lastTitleU = ''; $lastIdU = ''; $recentU = @()
                    }
                }
            }

            $snapU = [ordered]@{
                schema = 'bili-up-dynamics/0.1'; mid = $midU; uname = [string]$tu.uname; is_special = [bool]$tu.isSpecial
                checked_at = $checkedIso; ok = $okU; code = $codeU; message = $msgU
                error = $(if ($okU) { $null } else { $errU })
                pages_fetched = $pagesU; has_more = $hasMoreU; fetched_count = $uniq.Count
                last_dynamic_at = $lastAtU; last_dynamic_ts = $(if ($lastTsU -gt 0) { $lastTsU } else { $null })
                last_dynamic_title = $lastTitleU; last_dynamic_id = $lastIdU; recent_dynamics = @($recentU)
            }
            $snapSavedU = $true
            try {
                [void](Write-UpDynSnapshot -Dir $dirBy -Mid $midU -Json ($snapU | ConvertTo-Json -Depth 6) -Encoding $encU)
            } catch {
                $snapSavedU = $false
                $persistOkU = $false
                $okU = $false
                $errU = $(if ($errU) { $errU + '; ' } else { '' }) + 'snapshot write failed: ' + $_.Exception.Message
                Write-Log ('up-dynamics mid=' + $midU + ': ' + $errU) 'ERROR'
            }
            if ($apiOkU -and $okU -and $snapSavedU) { $upOk++ } else { $upErr++ }
            if ($apiOkU) { $upApiOk++ }
            Write-Log ('up-dynamics [' + $attemptedU + '/' + $targetsU.Count + '] mid=' + $midU + ' apiOk=' + $apiOkU + ' ok=' + ($okU -and $snapSavedU) + ' persisted=' + ($persistOkU -and $snapSavedU) + ' pages=' + $pagesU + ' items=' + $uniq.Count + ' last=' + [string]$lastAtU + ' new=' + $newThisU)
            if (-not $okU) { Write-Log ('up-dynamics mid=' + $midU + ': ' + $errU) 'WARN' }

            $isBlocked = (-not $okU) -and ($blockedCodes -contains $codeU)
            if ($isBlocked) { $blockedRun++; $lastBlockCode = $codeU } else { $blockedRun = 0 }
            if ($blockedRun -ge [Math]::Max(1, $UpDynAbortAfter)) { $aborted = $true; $abortReason = 'aborted after ' + $blockedRun + ' consecutive blocked responses (last code ' + $lastBlockCode + ')'; break }
            if ($isBlocked -and $UpDynCoolSec -gt 0 -and $ui -lt ($targetsU.Count - 1)) { Write-Log ('up-dynamics: blocked code ' + $codeU + ' -> cooldown ' + $UpDynCoolSec + 's'); Start-Sleep -Seconds $UpDynCoolSec }
        }
        if ($aborted) {
            $nowIsoA = [DateTimeOffset]::Now.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [System.Globalization.CultureInfo]::InvariantCulture)
            $abortFailA = 0
            for ($uj = $attemptedU; $uj -lt $targetsU.Count; $uj++) {
                $tj = $targetsU[$uj]; $mj = [string]$tj.mid
                $snapA = [ordered]@{ schema = 'bili-up-dynamics/0.1'; mid = $mj; uname = [string]$tj.uname; is_special = [bool]$tj.isSpecial; checked_at = $nowIsoA; ok = $false; code = $lastBlockCode; message = ''; error = ('not attempted: ' + $abortReason); pages_fetched = 0; has_more = $false; fetched_count = 0; last_dynamic_at = $null; last_dynamic_ts = $null; last_dynamic_title = ''; last_dynamic_id = ''; recent_dynamics = @() }
                $pa = Join-Path $dirBy ($mj + '.json'); $ta = Join-Path $dirBy ('.updyn-' + [guid]::NewGuid().ToString('N') + '.tmp')
                $wroteA = $false
                try {
                    [System.IO.File]::WriteAllText($ta, ($snapA | ConvertTo-Json -Depth 6), $encU)
                    if ([System.IO.File]::Exists($pa)) { [System.IO.File]::Replace($ta, $pa, [NullString]::Value) } else { [System.IO.File]::Move($ta, $pa) }
                    $wroteA = $true
                } catch {
                    try { if (Test-Path -LiteralPath $ta) { Remove-Item -LiteralPath $ta -Force } } catch { }
                    Write-Log ('up-dynamics mid=' + $mj + ': error snapshot write failed: ' + $_.Exception.Message) 'ERROR'
                }
                if (-not $wroteA) { $abortFailA++ }
                $upErr++
            }
            Write-Log ('up-dynamics: ' + $abortReason + '; remaining ' + ($targetsU.Count - $attemptedU) + ' UP(s) counted as errors; error snapshots written=' + (($targetsU.Count - $attemptedU) - $abortFailA) + ' failed=' + $abortFailA) 'WARN'
        }
        Write-Log ('up-dynamics: targets=' + $targetsU.Count + ' attempted=' + $attemptedU + ' apiOk=' + $upApiOk + ' ok=' + $upOk + ' error=' + $upErr + ' newRows=' + $upNew + ' -> ' + $dirBy)
        Stop-Browser -Port $Port -Proc $browser
        if ($upErr -gt 0) { exit 4 }
        exit 0
    }

    if ($Dms) {
        # Own-account DM export. Local only: the text also contains the other
        # party's words, so it is excluded from backups and sharing payloads.
        $surl = 'https://api.vc.bilibili.com/session_svr/v1/session_svr/get_sessions?session_type=1&group_fold=1&unfollow_fold=0&sort_rule=2&build=0&mobi_app=web'
        $sEnv = (Invoke-JsRetry -Port $Port -Expression ($JsProbe.Replace('__URL__', $surl).Replace('__LIMIT__', '4000000')) -TimeoutMs 90000) | ConvertFrom-Json
        $sj = $sEnv.body | ConvertFrom-Json
        if ($sj.code -ne 0) { Write-Log ("dm sessions failed: " + $sj.code) 'ERROR'; Stop-Browser -Port $Port -Proc $browser; exit 4 }
        $sessions = @($sj.data.session_list)
        $now = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $sbS = New-Object System.Text.StringBuilder
        $msgDir = Join-Path $DirDms 'messages'
        if (-not (Test-Path $msgDir)) { New-Item -ItemType Directory -Force -Path $msgDir | Out-Null }
        $taken = 0
        foreach ($s in $sessions) {
            if ($taken -ge $DmsLimit) { break }
            $taken++
            $talker = [int64]$s.talker_id
            $last = $s.last_msg
            $row = [pscustomobject]@{
                talker_id = $talker
                unread = [int]$s.unread_count
                last_ts = $(if ($last) { [int64]$last.timestamp } else { 0 })
                last_from_me = $(if ($last) { ([int64]$last.sender_uid -eq [int64]$st.mid) } else { $false })
                captured_at = $now
            }
            [void]$sbS.Append((($row | ConvertTo-Json -Compress)) + "`n")
            $murl = 'https://api.vc.bilibili.com/svr_sync/v1/svr_sync/fetch_session_msgs?talker_id=' + $talker + '&session_type=1&size=20&build=0&mobi_app=web'
            $mEnv = (Invoke-JsRetry -Port $Port -Expression ($JsProbe.Replace('__URL__', $murl).Replace('__LIMIT__', '2000000')) -TimeoutMs 60000) | ConvertFrom-Json
            $mj = $mEnv.body | ConvertFrom-Json
            if ($mj.code -ne 0) { Write-Log ("  talker {0}: messages failed {1}" -f $talker, $mj.code) 'WARN'; continue }
            $sbM = New-Object System.Text.StringBuilder
            foreach ($m in @($mj.data.messages)) {
                $content = [string]$m.content
                if ($content.Length -gt 300) { $content = $content.Substring(0, 300) }
                $mrow = [pscustomobject]@{
                    ts = [int64]$m.timestamp
                    from_me = ([int64]$m.sender_uid -ne $talker)
                    type = [int]$m.msg_type
                    content = $content
                }
                [void]$sbM.Append((($mrow | ConvertTo-Json -Compress)) + "`n")
            }
            [System.IO.File]::WriteAllText((Join-Path $msgDir ($talker.ToString() + '.jsonl')), $sbM.ToString(), (New-Object System.Text.UTF8Encoding($false)))
            Start-Sleep -Milliseconds 400
        }
        [System.IO.File]::WriteAllText((Join-Path $DirDms $Ui.dmsSessionsFile), $sbS.ToString(), (New-Object System.Text.UTF8Encoding($false)))
        Write-Log ("dm: {0} session(s) captured (limit {1})" -f $taken, $DmsLimit)
        Stop-Browser -Port $Port -Proc $browser
        Write-RunResult -Mode 'dms' -ExitCode 0 -Extra @{ sessions = $taken }
        exit 0
    }

    if ($WatchLater) {
        $wurl = 'https://api.bilibili.com/x/v2/history/toview'
        $wraw = Invoke-JsRetry -Port $Port -Expression ($JsProbe.Replace('__URL__', $wurl).Replace('__LIMIT__', '2000000')) -TimeoutMs 90000
        $wEnv = $wraw | ConvertFrom-Json
        $wj = $wEnv.body | ConvertFrom-Json
        if ($wj.code -ne 0) { Write-Log ("watch-later failed: " + $wj.code) 'ERROR'; Stop-Browser -Port $Port -Proc $browser; exit 4 }
        $wItems = @($wj.data.list)
        $wNow = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $sbW = New-Object System.Text.StringBuilder
        foreach ($wIt in $wItems) {
            $wLine = $wIt | Select-Object *, @{ n = 'captured_at'; e = { $wNow } }
            [void]$sbW.Append((($wLine | ConvertTo-Json -Compress)) + "`n")
        }
        $wf = Join-Path $DirHistory $Ui.watchLaterFile
        [System.IO.File]::WriteAllText($wf, $sbW.ToString(), (New-Object System.Text.UTF8Encoding($false)))
        Write-Log ("watch-later: {0} item(s) -> {1}" -f $wItems.Count, $wf)
        Stop-Browser -Port $Port -Proc $browser
        Write-RunResult -Mode 'watchlater' -ExitCode 0 -Extra @{ count = $wItems.Count }
        exit 0
    }

    if ($Follow) {
        $st = (Invoke-JsRetry -Port $Port -Expression $JsLoginCheck -TimeoutMs 30000) | ConvertFrom-Json
        if (-not $st.isLogin) { Write-Log 'not logged in' 'ERROR'; Stop-Browser -Port $Port -Proc $browser; exit 4 }
        $mid = [string]$st.mid

        $tagsUrl = 'https://api.bilibili.com/x/relation/tags?vmid=' + $mid
        $rj = (Invoke-JsRetry -Port $Port -Expression ($JsProbe.Replace('__URL__', $tagsUrl).Replace('__LIMIT__', '2000000')) -TimeoutMs 60000) | ConvertFrom-Json
        $tj = $rj.body | ConvertFrom-Json
        if ($tj.code -ne 0) { Write-Log ('relation/tags failed: ' + $tj.code) 'ERROR'; Stop-Browser -Port $Port -Proc $browser; exit 4 }
        $groups = @($tj.data)
        Write-Log ('follow groups: {0}' -f $groups.Count)

        $utf8 = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText((Join-Path $DirFollow 'groups.json'), ($groups | ConvertTo-Json -Depth 5), $utf8)

        $members = New-Object System.Collections.ArrayList
        foreach ($g in $groups) {
            $tagId = [int64]$g.tagid
            if ($tagId -eq 0 -and -not $IncludeAllFollows) {
                Write-Log ('skip default group: {0} people (use -IncludeAllFollows)' -f $g.count)
                continue
            }
            $pn = 1
            $got = 0
            while ($pn -le 80) {
                $u = 'https://api.bilibili.com/x/relation/tag?tagid=' + $tagId + '&pn=' + $pn + '&ps=50&vmid=' + $mid
                $rr = (Invoke-JsRetry -Port $Port -Expression ($JsProbe.Replace('__URL__', $u).Replace('__LIMIT__', '2000000')) -TimeoutMs 60000) | ConvertFrom-Json
                $bj = $rr.body | ConvertFrom-Json
                if ($bj.code -ne 0) { Write-Log ('group {0} page {1} failed: {2}' -f $g.name, $pn, $bj.code) 'WARN'; break }
                $list = @($bj.data)
                if ($list.Count -eq 0) { break }
                foreach ($m in $list) {
                    $off = -1
                    if ($m.official_verify) { $off = [int]$m.official_verify.type }
                    $vipType = 0
                    if ($m.vip) { $vipType = [int]$m.vip.vipType }
                    [void]$members.Add([pscustomobject]@{
                        tagid    = $tagId
                        tag      = [string]$g.name
                        mid      = [int64]$m.mid
                        uname    = [string]$m.uname
                        sign     = [string]$m.sign
                        official = $off
                        vip      = $vipType
                        # follow_time comes free in the same relation/tag response
                        # (the older single-user endpoint calls it mtime).
                        follow_time = [int64]$(if ($m.PSObject.Properties['follow_time']) { $m.follow_time } else { 0 })
                    })
                }
                $got += $list.Count
                if ($list.Count -lt 50) { break }
                $pn++
                Start-Sleep -Milliseconds 700
            }
            Write-Log ('group {0}: {1} member(s)' -f $g.name, $got)
            Start-Sleep -Milliseconds 600
        }

        # Follow time: the batch endpoint returns follow_time as null, so the
        # value only comes from /x/relation?fid= (field name mtime there). One
        # request per followed user, hence the per-run cap; members already
        # resolved are skipped, so a big account fills in over several runs.
        # Default 0 = off: this is the one place that costs a request per
        # followed user, so the public build leaves it to the user.
        $ftMax = 0
        if ($Cfg -and $Cfg.PSObject.Properties['FollowTimeMax'] -and $null -ne $Cfg.FollowTimeMax) { $ftMax = [int]$Cfg.FollowTimeMax }
        if ($ftMax -gt 0) {
            $need = @($members | Where-Object { [int64]$_.follow_time -le 0 })
            if ($need.Count -gt 0) {
                $todo = @($need | Select-Object -First $ftMax)
                Write-Log ('follow_time: {0} of {1} unknown, fetching {2}' -f $need.Count, $members.Count, $todo.Count)
                $okFt = 0
                $failFt = 0
                foreach ($m in $todo) {
                    try {
                        $ftUrl = 'https://api.bilibili.com/x/relation?fid=' + [string]$m.mid
                        $ftRaw = (Invoke-JsRetry -Port $Port -Expression ($JsProbe.Replace('__URL__', $ftUrl).Replace('__LIMIT__', '4000')) -TimeoutMs 30000) | ConvertFrom-Json
                        $ftJson = $ftRaw.body | ConvertFrom-Json
                        if ($ftJson.code -eq 0 -and $ftJson.data -and [int64]$ftJson.data.mtime -gt 0) {
                            $m.follow_time = [int64]$ftJson.data.mtime
                            $okFt++
                        }
                        else { $failFt++ }
                    }
                    catch { $failFt++ }
                    Start-Sleep -Milliseconds 700
                }
                Write-Log ('follow_time: ok={0} fail={1}' -f $okFt, $failFt)
            }
        }
        $sb = New-Object System.Text.StringBuilder
        foreach ($m in $members) { [void]$sb.Append((($m | ConvertTo-Json -Compress)) + "`n") }
        [System.IO.File]::WriteAllText((Join-Path $DirFollow 'members.jsonl'), $sb.ToString(), $utf8)
        Write-Log ('members written: {0}' -f $members.Count)

        # recent heavy rotation, derived from the local history archive
        $specialSet = @{}
        $tagOf = @{}
        foreach ($m in $members) {
            $un = [string]$m.uname
            if ($m.tagid -eq [int64](-10)) { $specialSet[$un] = $true }
            if (-not $tagOf.ContainsKey($un)) { $tagOf[$un] = [string]$m.tag }
        }

        $cutoff = [DateTimeOffset]::UtcNow.AddDays(-30).ToUnixTimeSeconds()
        $recent = @()
        foreach ($hf in Get-ChildItem $DirHistory -Filter '*.jsonl' -ErrorAction SilentlyContinue) {
            foreach ($line in [System.IO.File]::ReadLines($hf.FullName)) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                try { $rec = $line | ConvertFrom-Json } catch { continue }
                if ([int64]$rec.view_at -ge $cutoff -and $rec.author) { $recent += $rec }
            }
        }
        $hotUp = @()
        foreach ($g2 in ($recent | Group-Object author | Sort-Object Count -Descending | Select-Object -First 20)) {
            $secs = (($g2.Group | Where-Object { $_.progress -gt 0 } | Measure-Object progress -Sum).Sum)
            if (-not $secs) { $secs = 0 }
            $hotUp += [pscustomobject]@{
                author  = $g2.Name
                count   = $g2.Count
                hours   = [math]::Round($secs / 3600, 2)
                special = [bool]$specialSet[$g2.Name]
                tag     = [string]$tagOf[$g2.Name]
            }
        }
        [System.IO.File]::WriteAllText((Join-Path $DirFollow 'recent-top30d.json'), ($hotUp | ConvertTo-Json -Depth 4), $utf8)
        Write-Log ('recent top uploaders (30d): {0}' -f $hotUp.Count)

        Stop-Browser -Port $Port -Proc $browser
        Write-RunResult -Mode 'follow' -ExitCode 0 -Extra @{ groups = $groups.Count; members = $members.Count; top30d = $hotUp.Count }
        Write-Log ('=== follow done | groups={0} members={1} ===' -f $groups.Count, $members.Count)
        exit 0
    }

    if ($FavFolders) {
        $ff = Get-FavFolders -Port $Port
        if ($null -eq $ff) { Write-Log "favfolders: failed" "ERROR"; Stop-Browser -Port $Port -Proc $browser; exit 4 }
        try {
            $orderNames = @($ff | ForEach-Object { [string]$_.title })
            [System.IO.File]::WriteAllText((Join-Path $DirFav 'folder-order.json'), ($orderNames | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
            Write-Log ('folder order saved: ' + $orderNames.Count + ' folder(s)')
        } catch { Write-Log ('folder order write failed: ' + $_.Exception.Message) 'WARN' }
        $raw = ($ff | ConvertTo-Json -Depth 4 -Compress)
        Stop-Browser -Port $Port -Proc $browser
        exit 0
    }

    if ($Fav) {
        $foldersRaw = Get-FavFolders -Port $Port
        if ($null -eq $foldersRaw) { throw "folder list failed" }
        $folders = @($foldersRaw)
        # Persist the raw API order (the user's own folder order) for the
        # settings page, independent of this run's filters.
        try {
            $orderNames = @($foldersRaw | ForEach-Object { [string]$_.title })
            [System.IO.File]::WriteAllText((Join-Path $DirFav 'folder-order.json'), ($orderNames | ConvertTo-Json), (New-Object System.Text.UTF8Encoding($false)))
        } catch { }
        $fj = [pscustomobject]@{ ok = $true }
        if ($FavOnly -and $FavOnly.Count -gt 0) {
            $folders = @($folders | Where-Object {
                $hit = $false
                foreach ($pat in $FavOnly) { if ($_.title -like "*$pat*") { $hit = $true } }
                $hit
            })
        }
        # Per-folder plan: the settings page owns the order and the level
        # (full / daily / skip). FolderWeight stays as the fallback for folders
        # the plan does not mention, so older configs keep working.
        foreach ($f in $folders) {
            $wf = Get-FolderWeight -Cfg $Cfg -Name ([string]$f.title)
            $f | Add-Member -NotePropertyName weight -NotePropertyValue $wf -Force
            $lv = Get-FavPlanLevel -Cfg $Cfg -Name ([string]$f.title)
            $f | Add-Member -NotePropertyName level -NotePropertyValue $lv -Force
        }
        if (-not $Force) {
            $before = $folders.Count
            if ($FavIncremental -or $FavRollPages -gt 0 -or $FavFreshPages -gt 0) {
                # quick / rolling runs: skip means never, daily and full both collect
                $folders = @($folders | Where-Object { [string]$_.level -ne 'skip' })
            } else {
                # weekly full run: daily folders are incremental-only
                $folders = @($folders | Where-Object { [string]$_.level -eq 'full' })
            }
            if ($before -ne $folders.Count) {
                Write-Log ("plan filter: skipped {0} folder(s)" -f ($before - $folders.Count))
            }
        }
        # Plan order first (the drag order in the settings page), then weight.
        # With no plan yet the API order is kept, i.e. the user's own order.
        $folders = @($folders | Sort-Object -Property @{ Expression = {
                $r = Get-FavPlanRank -Cfg $Cfg -Name ([string]$_.title)
                if ($r -ge 0) { return $r }
                return 999
            } }, @{ Expression = { - [int]$_.weight } })
        Write-Log ('priority order: ' + (($folders | ForEach-Object { $_.title }) -join ' > '))
        if ($Top -gt 0 -and $folders.Count -gt $Top) {
            $folders = @($folders | Select-Object -First $Top)
            Write-Log ('-Top {0}: only the first {1} folder(s) this run' -f $Top, $folders.Count)
        }
        Write-Log ("fav mode: {0} folder(s) selected, cover={1}" -f $folders.Count, (-not $NoCover))
        if ($folders.Count -eq 0) { Write-Log 'no folder matched -FavOnly or filters' 'ERROR'; Stop-Browser -Port $Port -Proc $browser; exit 5 }

        if ($FavCheck) { $NoCover = $true }
        $w = if ($CoverWidth -gt 0) { $CoverWidth } elseif ($Cfg -and $Cfg.CoverWidth) { [int]$Cfg.CoverWidth } else { 320 }
        $favRes = Invoke-FavCollect -Port $Port -Folders $folders -MaxPages $FavMaxPages -CoverWidth $w -WithCover (-not $NoCover) -Force:$Force -FreshPages $FavFreshPages -RollPages $FavRollPages
        Stop-Browser -Port $Port -Proc $browser
        if ($Enrich) {
            $em = if ($EnrichMax -gt 0) { $EnrichMax } else { $EnrichBudget }
            $ed = if ($EnrichDelayMs -gt 0) { $EnrichDelayMs } else { $EnrichDelay }
            $en = Invoke-Enrich -Max $em -DelayMs $ed
            Write-Log ("=== enrich done | requested={0} ok={1} fail={2} ===" -f $en.Requested, $en.Ok, $en.Fail)
        }
        Write-Log ("=== fav done | total={0} new={1} invalid-new={2} ===" -f $favRes.Total, $favRes.New, $favRes.NewInvalid)
        Write-RunResult -Mode 'fav' -ExitCode 0 -Extra @{ total = $favRes.Total; added = $favRes.New; folders = $folders.Count; newInvalid = $favRes.NewInvalid }
        $notifyInvalid = $true
        if ($Cfg.PSObject.Properties['NotifyInvalid'] -and $null -ne $Cfg.NotifyInvalid) { $notifyInvalid = [bool]$Cfg.NotifyInvalid }
        if ($notifyInvalid -and $favRes.NewInvalid -gt 0) { [void](Show-InvalidToast -Count ([int]$favRes.NewInvalid)) }
        exit 0
    }

    if ($Status) {
        $raw = Invoke-JsRetry -Port $Port -Expression $JsLoginCheck -TimeoutMs 30000
        Write-Host $raw
        Write-Log ("status: " + $raw)
        Stop-Browser -Port $Port -Proc $browser
        exit 0
    }

    $state = Read-State
    $since = 0
    if (-not $Full -and $state.lastViewAt -gt 0) {
        # Overlap by 120s: two records can share the boundary second, and the
        # on-disk dedupe makes the overlap cost nothing.
        $since = [int64]$state.lastViewAt - 120
        if ($since -lt 0) { $since = 0 }
    }
    Write-Log ("incremental cursor: since={0} (0 = full scan)" -f $since)

    $expr = $JsCollect.Replace('__MAX_PAGES__', [string]$MaxPages).Replace('__SINCE__', [string]$since)
    $raw = Invoke-JsRetry -Port $Port -Expression $expr -TimeoutMs 300000
    Stop-Browser -Port $Port -Proc $browser

    $res = $raw | ConvertFrom-Json
    if (-not $res.ok) {
        Write-Log ("collect failed: error={0} code={1} message={2}" -f $res.error, $res.code, $res.message) 'ERROR'
        exit 4
    }

    $records = @($res.list)
    Write-Log ("fetched {0} record(s) over {1} page(s); mid={2} uname={3}" -f $records.Count, $res.pages, $res.mid, $res.uname)

    $n = 0
    if ($records.Count -gt 0) {
        $ap = Append-Records -Records $records
        Write-Log ("appended {0} record(s), skipped {1} already on disk" -f $ap.Written, $ap.Skipped)
        $n = $ap.Written
        $newest = ($records | ForEach-Object { [int64]$_.view_at } | Measure-Object -Maximum).Maximum
        if ($newest -gt $state.lastViewAt) { $state.lastViewAt = $newest }
        $state.total = $state.total + $n
        $state.mid = [int64]$res.mid
    } else {
        Write-Log 'no new records (nothing watched since last run, or cursor caught up).'
    }
    $state.lastRun = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Write-State -State $state
    Write-Log ("=== done | total={0} lastViewAt={1} ===" -f $state.total, $state.lastViewAt)
    if ($Enrich) {
        $em = if ($EnrichMax -gt 0) { $EnrichMax } else { $EnrichBudget }
        $ed = if ($EnrichDelayMs -gt 0) { $EnrichDelayMs } else { $EnrichDelay }
        $en = Invoke-Enrich -Max $em -DelayMs $ed
        Write-Log ("=== enrich done | requested={0} ok={1} fail={2} ===" -f $en.Requested, $en.Ok, $en.Fail)
    }
    Write-RunResult -Mode 'history' -ExitCode 0 -Extra @{
        fetched = $records.Count; written = $n; total = $state.total; lastViewAt = $state.lastViewAt; pages = $res.pages
    }
    exit 0
}
catch {
    Write-Log ("FATAL: " + $_.Exception.Message) 'ERROR'
    if ($browser) { try { Stop-Browser -Port $Port -Proc $browser } catch { } }
    exit 1
}
