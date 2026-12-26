#requires -version 5.1
<#
  Local-only Bilibili column (read/cv) archiver.

  What it does
    - lists a UP's public articles through the space article API (WBI-signed,
      guest keys; no cookies are read or stored)
    - downloads each article's public HTML page and extracts the rendered body
    - converts the body to Markdown, optionally keeps only articles whose
      title or body contains one of the given keywords
    - writes one .md per article plus index.md / manifest.json / failures.txt
    - modes: sample (first N), once (all), update (all, skip existing files)

  What it deliberately does NOT do
    - no login state, no cookies, no SESSDATA
    - no comments, danmaku or private messages
    - no images by default (links are kept in the Markdown)
    - no guarantee of completeness: deleted / followers-only / paid articles
      are not visible to a guest; the list API can be rate-limited

  Usage
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\ext\archive-articles.ps1 -Mid 928915 -Mode sample -Limit 10
    powershell.exe ... -Mid 928915 -Mode once -Keywords "关键词1","关键词2"
    powershell.exe ... -Config .\articles.config.json -Mode update

  All script text is ASCII on purpose: Windows PowerShell 5.1 reads BOM-less
  .ps1 files as GBK, and one Chinese character would break parsing.
#>
[CmdletBinding()]
param(
    [string]$Mid = '',
    [string]$Out = '',
    [string]$Config = '',
    [ValidateSet('sample', 'once', 'update')]
    [string]$Mode = 'sample',
    [int]$Limit = 10,
    [string[]]$Keywords = @(),
    [int]$DelayMs = 1500,
    [switch]$Force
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
$Ua = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36'
$Ref = 'https://www.bilibili.com/'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ------------------------------------------------------------------ WBI (list only)
$WbiTable = @(
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35,
    27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13,
    37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4,
    22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52
)

function Get-MixinKey([string]$ImgKey, [string]$SubKey) {
    $raw = $ImgKey + $SubKey
    if ($raw.Length -lt 64) { throw ('WBI keys look truncated: ' + $raw.Length) }
    $sb = New-Object System.Text.StringBuilder
    foreach ($idx in $WbiTable) { [void]$sb.Append($raw[$idx]) }
    return $sb.ToString().Substring(0, 32)
}

function Get-SignedQuery([hashtable]$Params, [string]$MixinKey) {
    $sorted = @{}
    foreach ($k in $Params.Keys) { $sorted[$k] = [string]$Params[$k] }
    $sorted['wts'] = [string][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $parts = New-Object System.Collections.ArrayList
    foreach ($k in ($sorted.Keys | Sort-Object)) {
        $v = [regex]::Replace([string]$sorted[$k], "[!'()*]", '')
        [void]$parts.Add($k + '=' + [Uri]::EscapeDataString($v))
    }
    $query = $parts -join '&'
    $md5 = [Security.Cryptography.MD5]::Create()
    try { $hash = $md5.ComputeHash([Text.Encoding]::UTF8.GetBytes($query + $MixinKey)) }
    finally { $md5.Dispose() }
    $wrid = ([BitConverter]::ToString($hash)).Replace('-', '').ToLowerInvariant()
    return $query + '&w_rid=' + $wrid
}

function Get-WbiKeys {
    $h = @{ 'User-Agent' = $Ua; 'Referer' = $Ref }
    for ($i = 0; $i -lt 3; $i++) {
        try {
            $nav = Invoke-RestMethod -Uri 'https://api.bilibili.com/x/web-interface/nav' -Headers $h -TimeoutSec 25
            $img = ([string]$nav.data.wbi_img.img_url).Split('/')[-1].Split('.')[0]
            $sub = ([string]$nav.data.wbi_img.sub_url).Split('/')[-1].Split('.')[0]
            if ($img -and $sub) { return @{ Img = $img; Sub = $sub } }
        } catch { }
        Start-Sleep -Seconds 3
    }
    throw 'cannot get WBI keys from nav (guest)'
}

function Invoke-JsonGet([string]$Url, [int]$Retry = 3) {
    $h = @{ 'User-Agent' = $Ua; 'Referer' = $Ref; 'Accept' = 'application/json, text/plain, */*' }
    for ($i = 0; $i -lt $Retry; $i++) {
        try { return Invoke-RestMethod -Uri $Url -Headers $h -TimeoutSec 30 }
        catch { Start-Sleep -Seconds (2 + $i * 2) }
    }
    throw ('request failed: ' + $Url)
}

# ------------------------------------------------------------------ http / html
function Get-Html([string]$Url, [int]$Retry = 3) {
    for ($i = 0; $i -lt $Retry; $i++) {
        try {
            $req = [Net.HttpWebRequest]::Create($Url)
            $req.UserAgent = $Ua
            $req.Referer = $Ref
            $req.Accept = 'text/html,application/xhtml+xml'
            $req.Timeout = 30000
            $req.ReadWriteTimeout = 30000
            $resp = $req.GetResponse()
            try {
                $stream = $resp.GetResponseStream()
                $ms = New-Object IO.MemoryStream
                $stream.CopyTo($ms)
                $bytes = $ms.ToArray()
            } finally { $resp.Close() }
            return [Text.Encoding]::UTF8.GetString($bytes)
        } catch { Start-Sleep -Seconds (2 + $i * 2) }
    }
    throw ('page fetch failed: ' + $Url)
}

function Get-BodyContainer([string]$Html) {
    $markers = @('opus-module-content', 'article-holder', 'read-article-holder', 'article-content')
    foreach ($marker in $markers) {
        $idx = $Html.IndexOf($marker)
        if ($idx -lt 0) { continue }
        $start = $Html.LastIndexOf('<div', $idx)
        if ($start -lt 0) { continue }
        $pos = $start
        $depth = 0
        while ($true) {
            $open = $Html.IndexOf('<div', $pos)
            $close = $Html.IndexOf('</div>', $pos)
            if ($close -lt 0) { break }
            if ($open -ge 0 -and $open -lt $close) {
                $depth++
                $pos = $open + 4
            } else {
                $depth--
                $pos = $close + 6
                if ($depth -eq 0) {
                    return $Html.Substring($start, $pos - $start)
                }
            }
        }
    }
    return $null
}

function Convert-HtmlToMarkdown([string]$Fragment) {
    $s = $Fragment
    $s = [regex]::Replace($s, '(?is)<script.*?</script>', '')
    $s = [regex]::Replace($s, '(?is)<style.*?</style>', '')
    $s = [regex]::Replace($s, '(?is)<img[^>]*?src="([^"]+)"[^>]*>', "`n`n![](`$1)`n`n")
    $s = [regex]::Replace($s, '(?is)<a[^>]*?href="([^"]+)"[^>]*>(.*?)</a>', '[$2]($1)')
    for ($n = 6; $n -ge 1; $n--) {
        $s = [regex]::Replace($s, "(?is)<h$n[^>]*>", ("`n" + ('#' * $n) + ' '))
        $s = [regex]::Replace($s, "(?is)</h$n>", "`n")
    }
    $s = [regex]::Replace($s, '(?is)<li[^>]*>', '- ')
    $s = [regex]::Replace($s, '(?is)</li>', "`n")
    $s = [regex]::Replace($s, '(?is)<blockquote[^>]*>', '> ')
    $s = [regex]::Replace($s, '(?is)</blockquote>', "`n")
    $s = [regex]::Replace($s, '(?is)<br\s*/?>', "`n")
    $s = [regex]::Replace($s, '(?is)</p>', "`n`n")
    $s = [regex]::Replace($s, '(?is)<strong[^>]*>|<b[^>]*>', '**')
    $s = [regex]::Replace($s, '(?is)</strong>|</b>', '**')
    $s = [regex]::Replace($s, '(?is)<em[^>]*>|<i[^>]*>', '*')
    $s = [regex]::Replace($s, '(?is)</em>|</i>', '*')
    $s = [regex]::Replace($s, '(?is)<code[^>]*>', '`')
    $s = [regex]::Replace($s, '(?is)</code>', '`')
    $s = [regex]::Replace($s, '(?is)<[^>]+>', '')
    $s = [Net.WebUtility]::HtmlDecode($s)
    $s = $s.Replace('](//', '](https://')
    # Drop Bilibili CDN resize suffixes (@1192w etc.) so links point at originals.
    $s = [regex]::Replace($s, '(!\[\]\(https?://[^)]+?)@[^)]*\)', '$1)')
    $s = [regex]::Replace($s, '[ \t]+\n', "`n")
    $s = [regex]::Replace($s, '\n{3,}', "`n`n")
    return $s.Trim()
}

function Get-SafeName([string]$Text) {
    if (-not $Text) { return 'untitled' }
    $s = $Text -replace '[\\/:*?"<>|]', '_'
    $s = $s -replace '\s+', ' '
    $s = $s.Trim().TrimEnd('.', ' ')
    if ($s.Length -gt 60) { $s = $s.Substring(0, 60) }
    if (-not $s) { return 'untitled' }
    return $s
}

function Get-DateText([object]$Unix) {
    try { return ([DateTimeOffset]::FromUnixTimeSeconds([int64]$Unix)).ToLocalTime().ToString('yyyy-MM-dd HH:mm') }
    catch { return '' }
}

# ------------------------------------------------------------------ config / args
$cfg = $null
if ($Config) {
    if (-not (Test-Path $Config)) { throw ('config not found: ' + $Config) }
    $cfg = Get-Content -LiteralPath $Config -Raw -Encoding UTF8 | ConvertFrom-Json
}
if (-not $Mid) {
    if ($cfg -and $cfg.targets -and @($cfg.targets).Count -gt 0) { $Mid = [string]$cfg.targets[0].mid }
    else { throw 'Mid is required (-Mid or targets[0].mid in config)' }
}
if (-not $Out) {
    if ($cfg -and $cfg.output) { $Out = [string]$cfg.output } else { $Out = Join-Path $Root 'exports' }
}
if ($cfg) {
    if (-not $PSBoundParameters.ContainsKey('Keywords') -and $cfg.keywords) { $Keywords = @($cfg.keywords) }
    if (-not $PSBoundParameters.ContainsKey('DelayMs') -and $cfg.delayMs) { $DelayMs = [int]$cfg.delayMs }
    if (-not $PSBoundParameters.ContainsKey('Mode') -and $cfg.mode) { $Mode = [string]$cfg.mode }
    if (-not $PSBoundParameters.ContainsKey('Limit') -and $cfg.limit) { $Limit = [int]$cfg.limit }
}
if ($Mode -eq 'sample' -and $Limit -le 0) { $Limit = 10 }

# ------------------------------------------------------------------ list
$keys = Get-WbiKeys
$mixin = Get-MixinKey -ImgKey $keys.Img -SubKey $keys.Sub
$hList = @{ 'User-Agent' = $Ua; 'Referer' = ('https://space.bilibili.com/' + $Mid + '/article') }
$pageSize = 30
$page = 1
$articles = New-Object System.Collections.ArrayList
$total = $null
$listFail = 0

while ($true) {
    $q = Get-SignedQuery -Params @{ mid = $Mid; pn = [string]$page; ps = [string]$pageSize; sort = 'publish_time' } -MixinKey $mixin
    try {
        $resp = Invoke-RestMethod -Uri ('https://api.bilibili.com/x/space/wbi/article?' + $q) -Headers $hList -TimeoutSec 30
    } catch {
        $listFail++
        if ($listFail -ge 3) { throw ('article list failed after retries: ' + $_.Exception.Message) }
        Start-Sleep -Seconds 5
        continue
    }
    if ($resp.code -ne 0) { throw ('article list rejected: code=' + $resp.code + ' message=' + $resp.message) }
    if ($null -eq $total) { $total = [int]$resp.data.count }
    $batch = @($resp.data.articles)
    if ($batch.Count -eq 0) { break }
    foreach ($a in $batch) { [void]$articles.Add($a) }
    if ($articles.Count -ge $total) { break }
    $page++
    Start-Sleep -Milliseconds 600
}

# ------------------------------------------------------------------ up info
$upName = ''
try {
    $card = Invoke-RestMethod -Uri ('https://api.bilibili.com/x/web-interface/card?mid=' + $Mid) -Headers @{ 'User-Agent' = $Ua; 'Referer' = $Ref } -TimeoutSec 20
    if ($card.code -eq 0) { $upName = [string]$card.data.card.name }
} catch { }
if (-not $upName) { $upName = ('mid-' + $Mid) }

$outRoot = Join-Path $Out (Get-SafeName $upName)
$artDir = Join-Path $outRoot 'articles'
if (-not (Test-Path $artDir)) { New-Item -ItemType Directory -Force -Path $artDir | Out-Null }

# ------------------------------------------------------------------ manifest
$manifestPath = Join-Path $outRoot 'manifest.json'
$entries = @{}
if ($Mode -eq 'update' -and (Test-Path $manifestPath)) {
    try {
        $old = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($e in @($old.articles)) { $entries[[string]$e.id] = $e }
    } catch { }
}

$toProcess = @($articles)
if ($Mode -eq 'sample') { $toProcess = @($toProcess | Select-Object -First $Limit) }

$saved = 0
$skipped = 0
$filtered = 0
$failed = 0
$failLines = New-Object System.Collections.ArrayList

Write-Host ('UP: ' + $upName + ' (mid ' + $Mid + '), listed=' + $articles.Count + ' total=' + $total + ', processing=' + $toProcess.Count)

foreach ($a in $toProcess) {
    $id = [string]$a.id
    $title = [string]$a.title
    $safe = Get-SafeName $title
    $file = Join-Path $artDir ('cv' + $id + '_' + $safe + '.md')
    $rel = 'articles/' + [IO.Path]::GetFileName($file)

    if ($Mode -eq 'update' -and (Test-Path $file) -and -not $Force) {
        if (-not $entries.ContainsKey($id)) {
            $sha0 = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
            $entries[$id] = [pscustomobject]@{
                id = $id; title = $title; file = $rel; bytes = (Get-Item $file).Length;
                sha256 = $sha0; publish_time = [int64]$a.publish_time; words = [int]$a.words
            }
        }
        $skipped++
        continue
    }

    try {
        $md = ''
        $lastErr = ''
        for ($attempt = 0; $attempt -lt 3; $attempt++) {
            $url = 'https://www.bilibili.com/read/cv' + $id + '?spm_id_from=333.999.0.0'
            if ($attempt -gt 0) { $url = $url + '&_r=' + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }
            $html = Get-Html $url
            # The SPA shell embeds the class name inside its JS bundle; strip
            # scripts first so a marker in the bundle is never mistaken for content.
            $clean = [regex]::Replace($html, '(?is)<script.*?</script>', '')
            $frag = Get-BodyContainer $clean
            if (-not $frag) { $lastErr = 'no body container'; Start-Sleep -Seconds 2; continue }
            $md = Convert-HtmlToMarkdown $frag
            if ($md.Length -ge 80) { break }
            $lastErr = ('body too short: ' + $md.Length)
            Start-Sleep -Seconds 2
        }
        if ($md.Length -lt 80) { throw ('article body not rendered: ' + $lastErr) }

        $hay = $title + "`n" + $md
        if (@($Keywords).Count -gt 0) {
            $hit = $false
            foreach ($kw in $Keywords) {
                if ($kw -and $hay.IndexOf([string]$kw, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $hit = $true; break }
            }
            if (-not $hit) { $filtered++; continue }
        }

        $pub = Get-DateText $a.publish_time
        $now = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
        $head = @(
            ('# ' + $title),
            '',
            ('- UP: ' + $upName + ' (mid ' + $Mid + ')'),
            ('- Published: ' + $pub),
            ('- Link: https://www.bilibili.com/read/cv' + $id),
            ('- Fetched: ' + $now),
            ('- Words: ' + [string]$a.words),
            '',
            '---',
            ''
        ) -join "`r`n"
        $body = $head + $md + "`r`n"
        [IO.File]::WriteAllText($file, $body, (New-Object Text.UTF8Encoding($false)))

        $sha = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant()
        $entries[$id] = [pscustomobject]@{
            id = $id; title = $title; file = $rel; bytes = (Get-Item $file).Length;
            sha256 = $sha; publish_time = [int64]$a.publish_time; words = [int]$a.words
        }
        $saved++
    } catch {
        $failed++
        [void]$failLines.Add(('cv' + $id + "`t" + $title + "`t" + $_.Exception.Message))
    }

    if ($DelayMs -gt 0) { Start-Sleep -Milliseconds $DelayMs }
    if (($saved + $failed) % 10 -eq 0) { Write-Host ('  progress saved=' + $saved + ' failed=' + $failed) }
}

# ------------------------------------------------------------------ write outputs
$ordered = @($entries.Values | Sort-Object -Property publish_time -Descending)
$manifest = [pscustomobject]@{
    schema = 1
    generated = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    up = [pscustomobject]@{ mid = [int64]$Mid; name = $upName }
    mode = $Mode
    keywords = @($Keywords)
    listed = $articles.Count
    total = $total
    saved = $saved
    filtered = $filtered
    failed = $failed
    articles = $ordered
}
[IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))

$idx = New-Object System.Collections.ArrayList
[void]$idx.Add('# ' + $upName + ' - article index')
[void]$idx.Add('')
[void]$idx.Add('mid: ' + $Mid + '  |  listed: ' + $articles.Count + '  |  saved: ' + $entries.Count + '  |  generated: ' + $manifest.generated)
[void]$idx.Add('')
[void]$idx.Add('| cv | published | words | title | file |')
[void]$idx.Add('|---|---:|---:|---|---|')
foreach ($e in $ordered) {
    $t = ([string]$e.title).Replace('|', '\|')
    [void]$idx.Add('| ' + $e.id + ' | ' + (Get-DateText $e.publish_time) + ' | ' + $e.words + ' | ' + $t + ' | ' + $e.file + ' |')
}
[IO.File]::WriteAllText((Join-Path $outRoot 'index.md'), ($idx -join "`r`n"), (New-Object Text.UTF8Encoding($false)))

if ($failLines.Count -gt 0) {
    [IO.File]::WriteAllText((Join-Path $outRoot 'failures.txt'), ($failLines -join "`r`n"), (New-Object Text.UTF8Encoding($false)))
}

$readmeSrc = Join-Path $Root 'docs\article-archive-limits.md'
if (Test-Path $readmeSrc) { Copy-Item -LiteralPath $readmeSrc -Destination (Join-Path $outRoot 'README.md') -Force }

Write-Host ('DONE saved=' + $saved + ' skipped=' + $skipped + ' filtered=' + $filtered + ' failed=' + $failed)
Write-Host ('OUT ' + $outRoot)
