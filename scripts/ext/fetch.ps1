#requires -version 5.1
<#
  fetch.ps1 - fetch one video's play URL and download it.

  Pipeline (local credentials never leave the browser):
    1. launch the dedicated Edge profile on its own CDP port
    2. inside the page, ask nav for the WBI keys (and login state)
    3. compute the WBI signature in PowerShell (wts + w_rid)
    4. inside the page again, request x/player/wbi/playurl with that signature
    5. download the media straight from the CDN with a plain HTTP request
       (the CDN URL carries its own auth token; our cookies are NOT sent there)

  Only one video per run on purpose. There is no batch mode yet: mass
  downloading is a different risk and storage class, and this file exists to
  prove the flow first.

  Examples:
    .\scripts\ext\fetch.ps1 -Bvid BV1xx411c7mD -ListOnly
    .\scripts\ext\fetch.ps1 -Bvid BV1xx411c7mD
    .\scripts\ext\fetch.ps1 -Bvid BV1xx411c7mD -Quality 32 -OutDir D:\media

  Output: <DataRoot>/<Download>/<bvid>_<qn>.<ext> plus <bvid>.json manifest.
  The manifest never stores the CDN URL (it expires and embeds a token).

  NOTE: pure ASCII on purpose. PS 5.1 decodes BOM-less .ps1 as GBK.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$Bvid,
    [int64]$Cid = 0,
    [int]$Quality = 64,
    [string]$OutDir = '',
    [int]$Port = 9224,
    [switch]$Dash,
    [switch]$ListOnly,
    [switch]$KeepBrowser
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

$Cfg = $null
if (Test-Path $ConfigFile) {
    $Cfg = [System.IO.File]::ReadAllText($ConfigFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
}
if (-not $Cfg -or -not $Cfg.DataRoot) {
    Write-Host 'ERROR: config.json missing or has no DataRoot.'
    exit 2
}
$DataRoot = [string]$Cfg.DataRoot

function Get-DirName {
    param($C, [string]$Key, [string]$Fallback)
    if ($C -and $C.Dirs) {
        $p = $C.Dirs.PSObject.Properties[$Key]
        if ($p -and $p.Value) { return [string]$p.Value }
    }
    return $Fallback
}

if ($Bvid -notmatch '^BV[0-9A-Za-z]{10}$') {
    Write-Host ('ERROR: -Bvid must look like BV1xx411c7mD, got "' + $Bvid + '".')
    exit 2
}

$ProfileDir = Join-Path $DataRoot (Get-DirName $Cfg 'Profile' 'profile')
$DownloadDir = if ($OutDir -ne '') { $OutDir } else { Join-Path $DataRoot (Get-DirName $Cfg 'Download' 'downloads') }
$EdgeExe = if ($Cfg.BrowserExe) { [string]$Cfg.BrowserExe } else { 'C:\Program Files (x86)\Microsoft\Edge\Application\msedge.exe' }
if (-not (Test-Path $EdgeExe)) { $EdgeExe = 'C:\Program Files\Microsoft\Edge\Application\msedge.exe' }

foreach ($d in @($ProfileDir, $DownloadDir)) {
    if (-not (Test-Path $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}

function Write-Step {
    param([string]$Message)
    Write-Host ('[' + (Get-Date).ToString('HH:mm:ss') + '] ' + $Message)
}

# ---------------------------------------------------------------- CDP client
# Same approach as collect.ps1 (hand-rolled over System.Net.WebSockets). Kept
# in-file rather than shared so a bug here cannot break the daily collector;
# a future refactor can move both onto one module.

$script:CdpId = 0

function Wait-CdpReady {
    param([int]$Port, [int]$TimeoutSec = 40)
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            $v = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/version" -TimeoutSec 3
            if ($v.webSocketDebuggerUrl) { return $v }
        }
        catch { }
        Start-Sleep -Milliseconds 400
    }
    throw ('CDP never came up on port ' + $Port)
}

function Connect-Page {
    param([int]$Port)
    $deadline = (Get-Date).AddSeconds(20)
    while ((Get-Date) -lt $deadline) {
        try {
            $targets = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/list" -TimeoutSec 3
            $page = @($targets | Where-Object { $_.type -eq 'page' }) | Select-Object -First 1
            if ($page -and $page.webSocketDebuggerUrl) {
                $ws = New-Object System.Net.WebSockets.ClientWebSocket
                $ws.Options.KeepAliveInterval = [TimeSpan]::FromSeconds(20)
                $task = $ws.ConnectAsync([Uri]$page.webSocketDebuggerUrl, [System.Threading.CancellationToken]::None)
                if (-not $task.Wait(15000)) { throw 'CDP websocket connect timed out.' }
                return $ws
            }
        }
        catch { }
        Start-Sleep -Milliseconds 400
    }
    throw 'No CDP page target available.'
}

function Invoke-Cdp {
    param($Ws, [string]$Method, $Params = $null, [int]$TimeoutMs = 60000)

    $script:CdpId++
    $id = $script:CdpId
    $payload = @{ id = $id; method = $Method }
    if ($null -ne $Params) { $payload.params = $Params }

    $bytes = [System.Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 8 -Compress))
    $seg = [System.ArraySegment[byte]]::new($bytes)
    $t = $Ws.SendAsync($seg, [System.Net.WebSockets.WebSocketMessageType]::Text, $true, [System.Threading.CancellationToken]::None)
    if (-not $t.Wait(15000)) { throw 'CDP send timed out.' }

    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    $buf = New-Object byte[] 131072
    while ((Get-Date) -lt $deadline) {
        $sb = New-Object System.Text.StringBuilder
        while ($true) {
            $rseg = [System.ArraySegment[byte]]::new($buf)
            $rt = $Ws.ReceiveAsync($rseg, [System.Threading.CancellationToken]::None)
            if (-not $rt.Wait([int][Math]::Max(1000, ($deadline - (Get-Date)).TotalMilliseconds))) { throw 'CDP receive timed out.' }
            $res = $rt.Result
            if ($res.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) { throw 'CDP closed the socket.' }
            [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($buf, 0, $res.Count))
            if ($res.EndOfMessage) { break }
        }
        $msg = $sb.ToString()
        if ([string]::IsNullOrWhiteSpace($msg)) { continue }
        $obj = $msg | ConvertFrom-Json
        if ($obj.PSObject.Properties.Name -contains 'id' -and $obj.id -eq $id) {
            if ($obj.PSObject.Properties.Name -contains 'error') {
                throw ('CDP error on ' + $Method + ': ' + ($obj.error | ConvertTo-Json -Compress))
            }
            return $obj.result
        }
    }
    throw ('CDP call ' + $Method + ' timed out.')
}

function Invoke-Js {
    param($Ws, [string]$Expression, [int]$TimeoutMs = 60000)
    $res = Invoke-Cdp -Ws $Ws -Method 'Runtime.evaluate' -Params @{
        expression    = $Expression
        awaitPromise  = $true
        returnByValue = $true
        userGesture   = $true
    } -TimeoutMs $TimeoutMs
    if ($res.PSObject.Properties.Name -contains 'exceptionDetails' -and $null -ne $res.exceptionDetails) {
        throw ('JS exception: ' + ($res.exceptionDetails | ConvertTo-Json -Depth 6 -Compress))
    }
    return $res.result.value
}

# ---------------------------------------------------------------- WBI signing
# The mixing table is a published constant from Bilibili's public API docs
# (not code lifted from anyone); the MD5 comes from .NET itself.

$WbiTable = @(
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
    27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
    37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
    22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52
)

function Get-MixinKey {
    param([string]$ImgKey, [string]$SubKey)
    $raw = $ImgKey + $SubKey
    if ($raw.Length -lt 64) { throw ('WBI keys look truncated: ' + $raw.Length + ' chars') }
    $sb = New-Object System.Text.StringBuilder
    foreach ($idx in $WbiTable) { [void]$sb.Append($raw[$idx]) }
    return $sb.ToString().Substring(0, 32)
}

function Get-WbiQuery {
    param([hashtable]$Params, [string]$MixinKey)

    $sorted = @{}
    foreach ($k in $Params.Keys) { $sorted[$k] = [string]$Params[$k] }
    $sorted['wts'] = [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

    $parts = New-Object System.Collections.ArrayList
    foreach ($k in ($sorted.Keys | Sort-Object)) {
        $v = [string]$sorted[$k]
        # The spec strips !'()* before encoding.
        $v = [regex]::Replace($v, "[!'()*]", '')
        [void]$parts.Add($k + '=' + [System.Uri]::EscapeDataString($v))
    }
    $query = $parts -join '&'

    $md5 = [System.Security.Cryptography.MD5]::Create()
    try {
        $hash = $md5.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($query + $MixinKey))
    }
    finally { $md5.Dispose() }
    $wrid = ([BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()

    return $query + '&w_rid=' + $wrid
}

# ---------------------------------------------------------------- page scripts

$JsNav = @'
(async () => {
  try {
    const r = await fetch('https://api.bilibili.com/x/web-interface/nav', { credentials: 'include' });
    const j = await r.json();
    const d = j.data || {};
    const img = ((d.wbi_img || {}).img_url || '').split('/').pop().split('.')[0];
    const sub = ((d.wbi_img || {}).sub_url || '').split('/').pop().split('.')[0];
    return JSON.stringify({ ok: j.code === 0, code: j.code, isLogin: !!d.isLogin,
      mid: d.mid || 0, uname: d.uname || '', img: img, sub: sub });
  } catch (e) { return JSON.stringify({ ok: false, code: -999, error: String(e) }); }
})()
'@

$JsFetchJson = @'
(async () => {
  try {
    const r = await fetch('__URL__', { credentials: 'include' });
    const t = await r.text();
    return JSON.stringify({ status: r.status, body: t.slice(0, __LIMIT__) });
  } catch (e) { return JSON.stringify({ status: -1, error: String(e) }); }
})()
'@

$JsPageList = @'
(async () => {
  try {
    const r = await fetch('https://api.bilibili.com/x/player/pagelist?bvid=__BVID__', { credentials: 'include' });
    const j = await r.json();
    if (j.code !== 0) { return JSON.stringify({ ok: false, code: j.code, message: j.message }); }
    const pages = (j.data || []).map(function (p) { return { cid: p.cid, page: p.page, part: p.part || '' }; });
    return JSON.stringify({ ok: true, pages: pages });
  } catch (e) { return JSON.stringify({ ok: false, error: String(e) }); }
})()
'@

$JsView = @'
(async () => {
  try {
    const r = await fetch('https://api.bilibili.com/x/web-interface/view?bvid=__BVID__', { credentials: 'include' });
    const j = await r.json();
    if (j.code !== 0) { return JSON.stringify({ ok: false, code: j.code, message: j.message }); }
    const d = j.data || {};
    return JSON.stringify({ ok: true, title: d.title || '', duration: d.duration || 0,
      up: (d.owner || {}).name || '', pages: (d.pages || []).length });
  } catch (e) { return JSON.stringify({ ok: false, error: String(e) }); }
})()
'@

# ---------------------------------------------------------------- main

$browser = $null
$ws = $null
try {
    $existing = @(Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" |
                  Where-Object { $_.CommandLine -and $_.CommandLine -like "*$ProfileDir*" })
    if ($existing.Count -gt 0) {
        Write-Host ('A collector browser is already using this profile (pid ' + $existing[0].ProcessId + '). Try again later.')
        exit 8
    }

    Write-Step ('launching browser on port ' + $Port)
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
        '--disable-component-update',
        '--window-position=-32000,-32000',
        '--window-size=1024,768',
        'about:blank'
    )
    $browser = Start-Process -FilePath $EdgeExe -ArgumentList $argList -PassThru
    $null = Wait-CdpReady -Port $Port
    $ws = Connect-Page -Port $Port

    # Land on the video page, not on the API host: Bilibili's risk control
    # inspects Origin/Referer, and a request sent from api.bilibili.com comes
    # back as {"data":{"v_voucher":...}} instead of a play URL.
    [void](Invoke-Cdp -Ws $ws -Method 'Page.navigate' -Params @{ url = ('https://www.bilibili.com/video/' + $Bvid) } -TimeoutMs 30000)
    Start-Sleep -Seconds 4

    # --- WBI keys + login state
    $nav = (Invoke-Js -Ws $ws -Expression $JsNav) | ConvertFrom-Json
    if (-not $nav.ok) { Write-Host ('nav failed: code=' + $nav.code); exit 4 }
    Write-Step ('login=' + $nav.isLogin + ' mid=' + $nav.mid + ' wbiKeys=' + $nav.img.Length + '/' + $nav.sub.Length)
    if (-not $nav.img) { Write-Host 'ERROR: nav returned no wbi_img keys (interface changed?).'; exit 4 }

    $mixin = Get-MixinKey -ImgKey ([string]$nav.img) -SubKey ([string]$nav.sub)

    # --- cid + title
    $pl = (Invoke-Js -Ws $ws -Expression ($JsPageList.Replace('__BVID__', $Bvid))) | ConvertFrom-Json
    if (-not $pl.ok) { Write-Host ('pagelist failed: code=' + $pl.code + ' ' + $pl.message); exit 4 }
    # cid is a 11-digit int64; wrapping also covers the single-page case where
    # ConvertFrom-Json hands back one object instead of an array.
    $pages = @($pl.pages)
    if ($pages.Count -eq 0) { Write-Host 'ERROR: video has no pages (deleted?).'; exit 4 }

    if ($Cid -le 0) { $Cid = [int64]$pages[0].cid }
    $watch = (Invoke-Js -Ws $ws -Expression ($JsView.Replace('__BVID__', $Bvid))) | ConvertFrom-Json
    $title = ''
    if ($watch.ok) { $title = [string]$watch.title }
    Write-Step ('cid=' + $Cid + '  pages=' + $pl.pages.Count + '  title=' + $title)

    # --- signed playurl
    $fnval = 1
    if ($Dash) { $fnval = 4048 }
    $q = Get-WbiQuery -Params @{
        bvid            = $Bvid
        cid             = [string]$Cid
        qn              = [string]$Quality
        fnval           = [string]$fnval
        fnver           = '0'
        fourk           = '1'
        # The player sends these; omitting them is what triggers v_voucher.
        gaia_source     = ''
        from_client     = 'BROWSER'
        is_main_page    = 'true'
        need_fragment   = 'false'
        isGaiaAvoided   = 'false'
        voice_balance   = '1'
        web_location    = '1315873'
    } -MixinKey $mixin

    $playUrl = 'https://api.bilibili.com/x/player/wbi/playurl?' + $q
    $raw = (Invoke-Js -Ws $ws -Expression ($JsFetchJson.Replace('__URL__', $playUrl).Replace('__LIMIT__', '2000000'))) | ConvertFrom-Json
    if ($raw.status -ne 200) { Write-Host ('playurl http ' + $raw.status); exit 4 }

    $pj = $raw.body | ConvertFrom-Json
    if ($pj.code -ne 0) {
        Write-Host ('playurl failed: code=' + $pj.code + ' message=' + $pj.message)
        if ($pj.code -eq -403) { Write-Host 'Likely a signature problem or a video that requires a higher account tier.' }
        exit 4
    }

    $data = $pj.data
    Write-Step ('accept_quality=' + ($data.accept_quality -join ',') + '  current=' + $data.quality)

    $candidates = @()
    if ($data.dash -and $data.dash.video) {
        foreach ($v in $data.dash.video) {
            $vHost = ''
            try { $vHost = ([uri][string]$v.baseUrl).Host } catch { }
            $candidates += [pscustomobject]@{
                kind  = 'video'
                qn    = [int]$v.id
                codec = [string]$v.codecs
                size  = [int64]($v.bandwidth / 8)
                width = [int]$v.width
                height = [int]$v.height
                fps   = [double]$v.frameRate
                kbps  = [int64]($v.bandwidth / 1000)
                host  = $vHost
                url   = [string]$v.baseUrl
            }
        }
        foreach ($a in $data.dash.audio) {
            $aHost = ''
            try { $aHost = ([uri][string]$a.baseUrl).Host } catch { }
            $candidates += [pscustomobject]@{
                kind  = 'audio'
                qn    = [int]$a.id
                codec = [string]$a.codecs
                size  = [int64]($a.bandwidth / 8)
                width = 0
                height = 0
                fps   = 0
                kbps  = [int64]($a.bandwidth / 1000)
                host  = $aHost
                url   = [string]$a.baseUrl
            }
        }
    }
    elseif ($data.durl -and $data.durl.Count -gt 0) {
        $i = 0
        foreach ($d in $data.durl) {
            $candidates += [pscustomobject]@{
                kind  = 'durl'
                qn    = [int]$data.quality
                codec = [string]$data.format
                size  = [int64]$d.size
                width = 0
                height = 0
                fps   = 0
                kbps  = 0
                host  = ''
                url   = [string]$d.url
            }
            $i++
        }
    }

    if ($candidates.Count -eq 0) {
        Write-Host 'ERROR: playurl returned no downloadable stream.'
        $snip = [string]$raw.body
        if ($snip.Length -gt 500) { $snip = $snip.Substring(0, 500) }
        Write-Host ('raw: ' + $snip)
        exit 4
    }

    if ($ListOnly) {
        Write-Host ''
        $candidates | ForEach-Object {
            $res = ''
            if ($_.width -gt 0) { $res = ([string]$_.width + 'x' + [string]$_.height) }
            $fpsText = ''
            if ($_.fps -gt 0) { $fpsText = $_.fps.ToString('0.###') }
            [pscustomobject]@{
                kind  = $_.kind
                qn    = $_.qn
                res   = $res
                fps   = $fpsText
                codec = $_.codec
                kbps  = $_.kbps
                'MB/s' = [math]::Round($_.size / 1MB, 2)
                host  = $_.host
            }
        } | Format-Table -AutoSize | Out-String -Width 180
        exit 0
    }

    # --- download
    $pick = $null
    if ($Dash) {
        $pick = @($candidates | Where-Object { $_.kind -eq 'video' } | Sort-Object qn -Descending) | Select-Object -First 1
        if ($null -eq $pick) { Write-Host 'ERROR: -Dash asked for, but no DASH video stream returned.'; exit 4 }
        Write-Host 'NOTE: -Dash returns separate video/audio; merging needs ffmpeg, which this script does not do.'
    }
    else {
        $pick = @($candidates | Where-Object { $_.kind -eq 'durl' } | Select-Object -First 1) | Select-Object -First 1
        if ($null -eq $pick) {
            $pick = @($candidates | Where-Object { $_.kind -eq 'video' } | Sort-Object qn -Descending) | Select-Object -First 1
        }
    }

    $ext = 'mp4'
    if ($pick.codec -match 'flv') { $ext = 'flv' }
    $outFile = Join-Path $DownloadDir ($Bvid + '_' + [int]$pick.qn + '.' + $ext)

    Write-Step ('downloading ' + $pick.kind + ' qn=' + $pick.qn + ' -> ' + $outFile)

    $req = [System.Net.HttpWebRequest]::Create($pick.url)
    $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0 Safari/537.36'
    $req.Referer = 'https://www.bilibili.com/'
    $req.Timeout = 30000
    $req.ReadWriteTimeout = 600000

    $resp = $req.GetResponse()
    $expected = [int64]$resp.ContentLength
    $inStream = $resp.GetResponseStream()
    $outStream = [System.IO.File]::Create($outFile)
    try {
        $inStream.CopyTo($outStream, 131072)
    }
    finally {
        $outStream.Dispose()
        $inStream.Dispose()
        $resp.Dispose()
    }

    $actual = (Get-Item $outFile).Length
    Write-Step ('bytes=' + $actual + ' expected=' + $expected)

    $head = New-Object byte[] 12
    $fs = [System.IO.File]::OpenRead($outFile)
    try { [void]$fs.Read($head, 0, 12) } finally { $fs.Dispose() }
    $headText = [System.Text.Encoding]::ASCII.GetString($head)
    $looksOk = ($headText.Substring(4, 4) -eq 'ftyp') -or ($headText.Substring(0, 3) -eq 'FLV')
    Write-Step ('header=' + ($headText -replace '[^ -~]', '.') + ' looksLikeMedia=' + $looksOk)

    if (-not $looksOk) { Write-Host 'ERROR: downloaded bytes do not look like MP4/FLV.'; exit 5 }
    if ($expected -gt 0 -and $actual -ne $expected) { Write-Host 'ERROR: size mismatch (truncated download).'; exit 5 }

    $sha = [System.Security.Cryptography.SHA256]::Create()
    $hfs = [System.IO.File]::OpenRead($outFile)
    try { $hash = $sha.ComputeHash($hfs) } finally { $hfs.Dispose(); $sha.Dispose() }

    $manifest = [pscustomobject]@{
        schema       = 1
        bvid         = $Bvid
        cid          = [int64]$Cid
        title        = $title
        up           = $(if ($watch.ok) { [string]$watch.up } else { '' })
        kind         = [string]$pick.kind
        quality      = [int]$pick.qn
        codec        = [string]$pick.codec
        bytes        = [int64]$actual
        sha256       = ([BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
        file         = (Split-Path -Leaf $outFile)
        fetched_at   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        login_used   = [bool]$nav.isLogin
    }
    $manifestPath = Join-Path $DownloadDir ($Bvid + '.json')
    [System.IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))

    Write-Step ('done -> ' + $outFile)
    Write-Step ('manifest -> ' + $manifestPath)
    exit 0
}
catch {
    Write-Host ('FATAL: ' + $_.Exception.Message)
    exit 1
}
finally {
    if ($ws -and -not $KeepBrowser) { try { $ws.Dispose() } catch { } }
    if (-not $KeepBrowser) {
        try {
            $v = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/json/version" -TimeoutSec 3
            if ($v.webSocketDebuggerUrl) {
                $cws = New-Object System.Net.WebSockets.ClientWebSocket
                $ct = $cws.ConnectAsync([Uri]$v.webSocketDebuggerUrl, [System.Threading.CancellationToken]::None)
                if ($ct.Wait(5000)) { [void](Invoke-Cdp -Ws $cws -Method 'Browser.close' -TimeoutMs 5000) }
                $cws.Dispose()
            }
        }
        catch { }
        Start-Sleep -Seconds 2
        $left = @(Get-CimInstance Win32_Process -Filter "Name='msedge.exe'" |
                  Where-Object { $_.CommandLine -and $_.CommandLine -like "*$ProfileDir*" })
        if ($left.Count -gt 0) {
            Write-Host ('warning: ' + $left.Count + ' browser process(es) left behind for this profile.')
        }
    }
}
