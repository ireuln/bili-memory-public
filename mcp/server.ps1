#requires -version 5.1
<#
  mcp\server.ps1 - MCP stdio server over the read-only query surface.

  Why this file exists: an MCP client (Claude Desktop, an IDE agent, a harness)
  can only speak JSON-RPC over stdin/stdout. The archive already has one
  read-only query implementation (query.ps1 / report.ps1); this server is a thin
  transport in front of it. It does NOT re-implement filtering, time parsing or
  output shape: it builds a whitelisted argument vector, spawns
  powershell.exe -NoProfile -ExecutionPolicy Bypass -File <script>, and hands the
  child's stdout back unchanged when the exit code is 0.

  Transport: one JSON object per line, UTF-8 bytes on both ends. No dependencies,
  no HTTP, no SDK.

  HARD RULES (read before changing anything here):
    1. Read-only. The only file this server may ever create is the text-search
       index that query.ps1 keeps in <tool>\cache\ (documented, deletable, never
       in the data root). BILI_MCP_NO_CACHE=1 switches -Text to -NoIndex, which
       writes nothing at all and is slower.
    2. Never pass -OutFile, -OutList, -BuildIndex, -Table or -IndexDir. Those
       write files or change output shape. report.ps1 writes a markdown file by
       default, so it is ALWAYS called with -OutFile into %TEMP%, and that file
       is deleted in a finally block.
    3. Never create directories under the data root. report.ps1 would create its
       report folder on demand; if that folder is missing this server refuses to
       call it instead of letting it write.
    4. Never call collect.ps1, fetch.ps1, share.ps1, drafts.ps1, run-task.ps1,
       backup-*.ps1 or uninstall.ps1. No network, no browser, no tray.

  Environment:
    BILI_ROOT             tool folder (default: parent of the folder holding this file)
    BILI_PS               powershell executable (default: powershell.exe)
    BILI_MCP_NO_CACHE=1   force -NoIndex for -Text queries (slower, zero writes)
    BILI_QUERY_TIMEOUT_MS default 30000
    BILI_REPORT_TIMEOUT_MS default 120000

  NOTE: pure ASCII on purpose. Windows PowerShell 5.1 decodes BOM-less .ps1 as
  GBK; one non-ASCII byte here would break parsing. Chinese lives in config.json
  and in the markdown the archive produces.
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

# --- wire encoding ------------------------------------------------------------
# Byte level on purpose: StreamReader/Writer over the standard handles does not
# depend on a console existing, and it is the only way to be sure that a
# non-ASCII argument the client sends (a Chinese search term) arrives as UTF-8
# instead of being decoded with the ANSI code page.
try {
    $script:Reader = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), $script:Utf8, $true, 4096)
    $script:Writer = [System.IO.StreamWriter]::new([Console]::OpenStandardOutput(), $script:Utf8, 4096)
    $script:Writer.AutoFlush = $true
    $script:Writer.NewLine = "`n"
    # Diagnostics go to stderr through an explicit UTF-8 writer: Console.Error
    # would encode a data-root path with the ANSI code page and turn it to mojibake.
    $script:ErrWriter = [System.IO.StreamWriter]::new([Console]::OpenStandardError(), $script:Utf8, 1024)
    $script:ErrWriter.AutoFlush = $true
}
catch {
    [Console]::Error.WriteLine('bili-memory mcp: cannot open stdio: ' + $_.Exception.Message)
    exit 1
}

# --- configuration ------------------------------------------------------------
$script:Root = ''
if ($env:BILI_ROOT) {
    try { $script:Root = [System.IO.Path]::GetFullPath([string]$env:BILI_ROOT) }
    catch { $script:Root = [string]$env:BILI_ROOT }
}
if (-not $script:Root) { $script:Root = Split-Path -Parent (Split-Path -Parent $PSCommandPath) }

. (Join-Path $script:Root 'lib\paths.ps1')
$script:QueryScript = Get-BiliScriptPath -Name 'query.ps1' -Root $script:Root
$script:ReportScript = Get-BiliScriptPath -Name 'report.ps1' -Root $script:Root
$script:SelftestScript = Get-BiliScriptPath -Name 'selftest.ps1' -Root $script:Root
$script:PsExe = 'powershell.exe'
if ($env:BILI_PS) { $script:PsExe = [string]$env:BILI_PS }
$script:NoCache = ($env:BILI_MCP_NO_CACHE -eq '1')

function Get-EnvMs {
    param([string]$Name, [int]$Default)
    # $env:<literal> only works with a literal name, so go through the API.
    $raw = [string][System.Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    $n = 0
    if ([int]::TryParse($raw, [ref]$n) -and $n -gt 0) { return $n }
    return $Default
}
$script:QueryTimeoutMs = Get-EnvMs 'BILI_QUERY_TIMEOUT_MS' 30000
$script:ReportTimeoutMs = Get-EnvMs 'BILI_REPORT_TIMEOUT_MS' 120000

$script:Version = '0.1.0'
$script:DataRoot = ''
$script:ReportDir = ''
try {
    $cfgPath = Join-Path $script:Root 'config.json'
    if (Test-Path -LiteralPath $cfgPath) {
        $cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($cfg.DataRoot) {
            $script:DataRoot = [string]$cfg.DataRoot
            # Same rule as report.ps1: <DataRoot>\<Report.Dir>, default "reports".
            $repName = 'reports'
            if ($cfg.Report -and $cfg.Report.Dir) { $repName = [string]$cfg.Report.Dir }
            $script:ReportDir = Join-Path $script:DataRoot $repName
        }
    }
    $verPath = Join-Path $script:Root 'version.json'
    if (Test-Path -LiteralPath $verPath) {
        $ver = [System.IO.File]::ReadAllText($verPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        if ($ver.version) { $script:Version = [string]$ver.version }
    }
}
catch {
    [Console]::Error.WriteLine('bili-memory mcp: config read failed: ' + $_.Exception.Message)
}

function Write-Diag {
    param([string]$Text)
    if ($script:ErrWriter) {
        try {
            $script:ErrWriter.WriteLine('bili-memory mcp: ' + $Text)
            $script:ErrWriter.Flush()
            return
        }
        catch { }
    }
    try { [Console]::Error.WriteLine('bili-memory mcp: ' + $Text) } catch { }
}

if (-not (Test-Path -LiteralPath $script:QueryScript)) {
    Write-Diag ('query.ps1 not found under ' + $script:Root + ' - every tool call will fail. Set BILI_ROOT.')
}

# --- argument quoting ---------------------------------------------------------
# CreateProcess gives us one string, so every token needs Windows argv quoting:
# wrap in double quotes and escape backslashes only when they precede a quote,
# plus any trailing run of backslashes. Getting this wrong is an injection hole
# (a title containing a quote could smuggle "-OutFile <somewhere>"), hence the
# round-trip test in smoke.ps1.
function ConvertTo-ArgToken {
    param([string]$Value)
    if ([string]::IsNullOrEmpty($Value)) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq [char]92) { $backslashes++; continue }
        if ($ch -eq [char]34) {
            [void]$sb.Append([char]92, [int](($backslashes * 2) + 1))
            [void]$sb.Append([char]34)
            $backslashes = 0
            continue
        }
        if ($backslashes -gt 0) {
            [void]$sb.Append([char]92, [int]$backslashes)
            $backslashes = 0
        }
        [void]$sb.Append($ch)
    }
    if ($backslashes -gt 0) { [void]$sb.Append([char]92, [int]($backslashes * 2)) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

# --- child process ------------------------------------------------------------
# Reads both pipes asynchronously so a large envelope cannot deadlock, and waits
# with a timeout so a stuck child can be killed instead of wedging the server.
function Invoke-Bili {
    param(
        [string]$ScriptPath,
        [string[]]$ArgTokens,
        [int]$TimeoutMs
    )

    $result = [ordered]@{
        kind    = 'ok'
        exit    = -1
        out     = ''
        err     = ''
        message = ''
    }

    if (-not (Test-Path -LiteralPath $ScriptPath)) {
        $result.kind = 'missing'
        $result.message = 'script not found: ' + $ScriptPath
        return $result
    }

    $tokens = New-Object System.Collections.ArrayList
    foreach ($t in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $ScriptPath)) {
        [void]$tokens.Add((ConvertTo-ArgToken ([string]$t)))
    }
    foreach ($t in $ArgTokens) { [void]$tokens.Add((ConvertTo-ArgToken ([string]$t))) }
    $argLine = $tokens -join ' '

    $psi = [System.Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $script:PsExe
    $psi.Arguments = $argLine
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.WorkingDirectory = $script:Root
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = $script:Utf8
    $psi.StandardErrorEncoding = $script:Utf8

    $proc = $null
    try { $proc = [System.Diagnostics.Process]::Start($psi) }
    catch {
        $result.kind = 'start'
        $result.message = 'cannot start ' + $script:PsExe + ': ' + $_.Exception.Message
        return $result
    }

    # The child must never read the protocol stream that our client is writing to.
    try { $proc.StandardInput.Close() } catch { }

    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    $exited = $proc.WaitForExit($TimeoutMs)
    if (-not $exited) {
        try { $proc.Kill() } catch { }
        try { [void]$proc.WaitForExit(5000) } catch { }
        $result.kind = 'timeout'
        $result.message = ('timeout after ' + $TimeoutMs + ' ms')
    }
    try { if ($outTask.Wait(5000)) { $result.out = [string]$outTask.Result } } catch { }
    try { if ($errTask.Wait(5000)) { $result.err = [string]$errTask.Result } } catch { }
    if ($exited) {
        try { $result.exit = $proc.ExitCode } catch { }
    }
    try { $proc.Dispose() } catch { }
    return $result
}

function Get-FailureText {
    param($Result, [string]$Who)
    $detail = ''
    if ($Result.err) { $detail = ([string]$Result.err).Trim() }
    if ($Result.out) {
        $main = ([string]$Result.out).Trim()
        if ($main) {
            if ($detail) { $detail = $main + ' | stderr: ' + $detail } else { $detail = $main }
        }
    }
    if ($detail.Length -gt 1200) { $detail = $detail.Substring(0, 1200) + '... (truncated)' }
    if (-not $detail) { $detail = '(no output)' }
    $head = ''
    switch ([int]$Result.exit) {
        2 { $head = 'argument or config error (exit 2)' }
        3 { $head = 'data directory missing (exit 3)' }
        1 { $head = 'PowerShell error (exit 1)' }
        default { $head = ('failed (exit ' + [string]$Result.exit + ')') }
    }
    return ($Who + ': ' + $head + ': ' + $detail)
}

function ConvertFrom-JsonText {
    # Returns $null on success with the parsed object in Parsed, or an error string.
    param([string]$Text)
    $holder = [ordered]@{ ok = $false; parsed = $null; error = '' }
    if ([string]::IsNullOrWhiteSpace($Text)) {
        $holder.error = 'empty output'
        return $holder
    }
    try {
        $holder.parsed = $Text | ConvertFrom-Json
        $holder.ok = $true
    }
    catch {
        $holder.error = 'output is not valid JSON: ' + $_.Exception.Message
    }
    return $holder
}

# --- parameter helpers --------------------------------------------------------
# Anything the caller gets wrong is reported as JSON-RPC -32602 with a message a
# model can act on, instead of PowerShell's parameter-binder prose.

function Throw-Param {
    param([string]$Text)
    throw ('PARAM:' + $Text)
}

function Get-ParamProperty {
    param($Params, [string]$Name)
    if ($null -eq $Params) { return $null }
    return $Params.PSObject.Properties[$Name]
}

function Assert-KnownKeys {
    param($Params, [string[]]$Allowed)
    if ($null -eq $Params) { return }
    foreach ($pr in $Params.PSObject.Properties) {
        if ($Allowed -notcontains $pr.Name) {
            Throw-Param ("unknown argument '" + $pr.Name + "'; allowed: " + ($Allowed -join ', '))
        }
    }
}

function Get-StringParam {
    param($Params, [string]$Name, [string]$Default = '')
    $pr = Get-ParamProperty $Params $Name
    if ($null -eq $pr -or $null -eq $pr.Value) { return $Default }
    $v = $pr.Value
    if ($v -isnot [string]) { Throw-Param ("'" + $Name + "' must be a string") }
    if ($v.Length -gt 200) { Throw-Param ("'" + $Name + "' is longer than 200 characters") }
    if ($v -match '[\x00-\x1f]') { Throw-Param ("'" + $Name + "' contains control characters") }
    return [string]$v
}

function Get-IntParam {
    param($Params, [string]$Name, [int]$Default, [int]$Min, [int]$Max)
    $pr = Get-ParamProperty $Params $Name
    if ($null -eq $pr -or $null -eq $pr.Value) { return $Default }
    $v = $pr.Value
    $isNumber = ($v -is [int]) -or ($v -is [int64]) -or ($v -is [int16]) -or ($v -is [double]) -or ($v -is [decimal]) -or ($v -is [single])
    if (-not $isNumber) { Throw-Param ("'" + $Name + "' must be an integer") }
    $d = [double]$v
    if ($d -ne [math]::Floor($d)) { Throw-Param ("'" + $Name + "' must be an integer") }
    if ($d -lt $Min -or $d -gt $Max) {
        Throw-Param ("'" + $Name + "' must be between " + $Min + ' and ' + $Max)
    }
    return [int]$d
}

function Get-BoolParam {
    param($Params, [string]$Name, [bool]$Default)
    $pr = Get-ParamProperty $Params $Name
    if ($null -eq $pr -or $null -eq $pr.Value) { return $Default }
    if ($pr.Value -isnot [bool]) { Throw-Param ("'" + $Name + "' must be true or false") }
    return [bool]$pr.Value
}

function Get-EnumParam {
    param($Params, [string]$Name, [string[]]$Allowed, [string]$Default)
    $pr = Get-ParamProperty $Params $Name
    if ($null -eq $pr -or $null -eq $pr.Value) { return $Default }
    $v = $pr.Value
    if ($v -isnot [string]) { Throw-Param ("'" + $Name + "' must be a string") }
    foreach ($a in $Allowed) {
        if ($a -eq $v) { return $a }
    }
    Throw-Param ("'" + $Name + "' must be one of: " + ($Allowed -join ', '))
    return $Default
}

# --- results ------------------------------------------------------------------
function New-TextResult {
    param([string]$Text, [bool]$IsError = $false)
    return [ordered]@{
        content = @([ordered]@{ type = 'text'; text = $Text })
        isError = $IsError
    }
}

# --- tools --------------------------------------------------------------------

function Invoke-QueryTool {
    param($Params)
    Assert-KnownKeys $Params @('from', 'to', 'up', 'tag', 'title', 'text', 'bvid', 'folder', 'source', 'limit', 'sort', 'ascending', 'with_content')

    $pFrom = Get-StringParam $Params 'from'
    $pTo = Get-StringParam $Params 'to'
    $pUp = Get-StringParam $Params 'up'
    $pTag = Get-StringParam $Params 'tag'
    $pTitle = Get-StringParam $Params 'title'
    $pText = Get-StringParam $Params 'text'
    $pBvid = Get-StringParam $Params 'bvid'
    $pFolder = Get-StringParam $Params 'folder'
    $pSource = Get-EnumParam $Params 'source' @('history', 'fav', 'both') 'both'
    $pLimit = Get-IntParam $Params 'limit' 50 1 200
    $pSort = Get-EnumParam $Params 'sort' @('time', 'completion', 'duration') 'time'
    $pAscending = Get-BoolParam $Params 'ascending' $false
    $pWithContent = Get-BoolParam $Params 'with_content' $false

    $tokens = New-Object System.Collections.ArrayList
    [void]$tokens.Add('-Json')
    if ($pFrom) { [void]$tokens.Add('-From'); [void]$tokens.Add($pFrom) }
    if ($pTo) { [void]$tokens.Add('-To'); [void]$tokens.Add($pTo) }
    if ($pUp) { [void]$tokens.Add('-Up'); [void]$tokens.Add($pUp) }
    if ($pTag) { [void]$tokens.Add('-Tag'); [void]$tokens.Add($pTag) }
    if ($pTitle) { [void]$tokens.Add('-Title'); [void]$tokens.Add($pTitle) }
    if ($pText) { [void]$tokens.Add('-Text'); [void]$tokens.Add($pText) }
    if ($pBvid) { [void]$tokens.Add('-Bvid'); [void]$tokens.Add($pBvid) }
    if ($pFolder) { [void]$tokens.Add('-Folder'); [void]$tokens.Add($pFolder) }
    [void]$tokens.Add('-Source'); [void]$tokens.Add($pSource)
    [void]$tokens.Add('-Limit'); [void]$tokens.Add([string]$pLimit)
    [void]$tokens.Add('-Sort'); [void]$tokens.Add($pSort)
    if ($pAscending) { [void]$tokens.Add('-Ascending') }
    if ($pWithContent) { [void]$tokens.Add('-WithContent') }
    if ($pText -and $script:NoCache) { [void]$tokens.Add('-NoIndex') }

    $r = Invoke-Bili -ScriptPath $script:QueryScript -ArgTokens @($tokens) -TimeoutMs $script:QueryTimeoutMs
    if ($r.kind -ne 'ok') { return (New-TextResult ([string]$r.message) $true) }
    if ([int]$r.exit -ne 0) { return (New-TextResult (Get-FailureText $r 'query.ps1') $true) }

    # Hand back exactly what query.ps1 printed: the JSON envelope is the contract,
    # and re-serialising it would reorder fields and invite drift.
    $text = ([string]$r.out).Trim()
    $parsed = ConvertFrom-JsonText $text
    if (-not $parsed.ok) {
        $head = $text
        if ($head.Length -gt 500) { $head = $head.Substring(0, 500) + '...' }
        return (New-TextResult ('query.ps1 exited 0 but ' + [string]$parsed.error + ': ' + $head) $true)
    }
    return (New-TextResult $text $false)
}

function Invoke-ReportTool {
    param($Params)
    Assert-KnownKeys $Params @('top_n', 'format')

    $pTopN = Get-IntParam $Params 'top_n' 15 5 100
    $pFormat = Get-EnumParam $Params 'format' @('summary', 'markdown', 'both') 'both'

    if (-not $script:DataRoot) {
        return (New-TextResult 'config.json is missing or has no DataRoot; cannot locate the archive' $true)
    }
    # report.ps1 creates its report folder on demand. Creating it would be a write
    # into the data root, so refuse instead and tell the owner what to do.
    if (-not $script:ReportDir -or -not (Test-Path -LiteralPath $script:ReportDir)) {
        return (New-TextResult ('reports directory is missing: ' + $script:ReportDir + '. This server never creates folders under the data root; run report.ps1 once, or create that folder, then retry.') $true)
    }

    $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('bili-mcp-report-' + [guid]::NewGuid().ToString('N') + '.md')
    try {
        # -OutFile keeps the markdown out of the data root; the summary goes to stdout.
        $tokens = @('-Json', '-TopN', [string]$pTopN, '-OutFile', $tmp)
        $r = Invoke-Bili -ScriptPath $script:ReportScript -ArgTokens $tokens -TimeoutMs $script:ReportTimeoutMs
        if ($r.kind -ne 'ok') { return (New-TextResult ([string]$r.message) $true) }
        if ([int]$r.exit -ne 0) { return (New-TextResult (Get-FailureText $r 'report.ps1') $true) }

        $summary = ([string]$r.out).Trim()
        $parsed = ConvertFrom-JsonText $summary
        if (-not $parsed.ok) {
            $head = $summary
            if ($head.Length -gt 500) { $head = $head.Substring(0, 500) + '...' }
            return (New-TextResult ('report.ps1 exited 0 but ' + [string]$parsed.error + ': ' + $head) $true)
        }

        $markdown = ''
        if (Test-Path -LiteralPath $tmp) {
            $markdown = [System.IO.File]::ReadAllText($tmp, [System.Text.Encoding]::UTF8)
        }

        switch ($pFormat) {
            'summary' { return (New-TextResult $summary $false) }
            'markdown' { return (New-TextResult $markdown $false) }
        }
        # "both": keep the summary byte-identical by concatenating it into the object.
        $quoted = $markdown | ConvertTo-Json -Compress
        return (New-TextResult ('{"summary":' + $summary + ',"markdown":' + $quoted + '}') $false)
    }
    finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-ContentStatsTool {
    param($Params)
    Assert-KnownKeys $Params @()

    $r = Invoke-Bili -ScriptPath $script:QueryScript -ArgTokens @('-ContentStats', '-Json') -TimeoutMs $script:QueryTimeoutMs
    if ($r.kind -ne 'ok') { return (New-TextResult ([string]$r.message) $true) }
    if ([int]$r.exit -ne 0) { return (New-TextResult (Get-FailureText $r 'query.ps1 -ContentStats') $true) }

    $text = ([string]$r.out).Trim()
    $parsed = ConvertFrom-JsonText $text
    if (-not $parsed.ok) {
        $head = $text
        if ($head.Length -gt 500) { $head = $head.Substring(0, 500) + '...' }
        return (New-TextResult ('query.ps1 exited 0 but ' + [string]$parsed.error + ': ' + $head) $true)
    }
    return (New-TextResult $text $false)
}

function Invoke-ToolCall {
    param([string]$Name, $Params)
    switch ($Name) {
        'bili_query' { return (Invoke-QueryTool $Params) }
        'bili_report' { return (Invoke-ReportTool $Params) }
        'bili_content_stats' { return (Invoke-ContentStatsTool $Params) }
    }
    Throw-Param ("unknown tool '" + $Name + "'; available: bili_query, bili_report, bili_content_stats")
}

# --- tool schemas -------------------------------------------------------------
# Descriptions are the only instructions a client model sees, so they state the
# contract: read-only, offline, and the result is query.ps1's JSON envelope.

$script:Tools = @(
    [ordered]@{
        name        = 'bili_query'
        description = 'Read-only search over the local Bilibili archive (watch history and favourites). Returns the query.ps1 JSON envelope verbatim: schema, generated, query (echo of the filters), matched (total before -limit), returned, items[{source,bvid,aid,time,title,up,upMid,tag,folder,invalid,intro,link,completion,duration,progress,...}]. Offline, no network, never writes into the archive. Defaults: source=both, limit=50, sort=time.'
        inputSchema = [ordered]@{
            type                 = 'object'
            additionalProperties = $false
            properties           = [ordered]@{
                from          = [ordered]@{ type = 'string'; description = 'Lower time bound: yyyy-MM-dd, yyyy-MM-dd HH:mm, yyyy-MM-dd HH:mm:ss, slash variants, or yyyyMMdd. Empty means no bound.' }
                to            = [ordered]@{ type = 'string'; description = 'Upper time bound, same formats. A bare date includes that whole day.' }
                up            = [ordered]@{ type = 'string'; description = 'Uploader name fragment (case-insensitive substring) or a numeric UID.' }
                tag           = [ordered]@{ type = 'string'; description = 'Partition/tag name as stored in the archive.' }
                title         = [ordered]@{ type = 'string'; description = 'Title substring (case-insensitive).' }
                text          = [ordered]@{ type = 'string'; description = 'Keyword search across title, intro, uploader, folder and tag. Uses a local text index; the first run builds it in the tool cache folder (never in the archive). Slower without the index.' }
                bvid          = [ordered]@{ type = 'string'; description = 'Exact BV id, for example BV1xx411c7mD.' }
                folder        = [ordered]@{ type = 'string'; description = 'Favourites folder name. Only meaningful with source=fav or both.' }
                source        = [ordered]@{ type = 'string'; enum = @('history', 'fav', 'both'); default = 'both'; description = 'Which table to read.' }
                limit         = [ordered]@{ type = 'integer'; minimum = 1; maximum = 200; default = 50; description = 'Maximum rows to return. 200 is the cap; matched still reports the true total.' }
                sort          = [ordered]@{ type = 'string'; enum = @('time', 'completion', 'duration'); default = 'time'; description = 'Sort key.' }
                ascending     = [ordered]@{ type = 'boolean'; default = $false; description = 'Sort ascending instead of descending.' }
                with_content  = [ordered]@{ type = 'boolean'; default = $false; description = 'Add has_content to each item: whether the optional content folder (subtitles, notes) exists for that bvid.' }
            }
            required             = @()
        }
    }
    [ordered]@{
        name        = 'bili_report'
        description = 'Read-only statistics over the whole archive: watched hours, completion, active days, favourites by folder/year, invalid favourites, content layer size. Slower (about 8 seconds, it reads every row). The markdown report is written to a temporary file outside the archive and deleted afterwards. Returns JSON: {"summary": {...}, "markdown": "..."} for format=both.'
        inputSchema = [ordered]@{
            type                 = 'object'
            additionalProperties = $false
            properties           = [ordered]@{
                top_n  = [ordered]@{ type = 'integer'; minimum = 5; maximum = 100; default = 15; description = 'How many rows the ranking tables keep.' }
                format = [ordered]@{ type = 'string'; enum = @('summary', 'markdown', 'both'); default = 'both'; description = 'summary = JSON numbers only; markdown = the report text; both = one JSON object with both keys.' }
            }
            required             = @()
        }
    }
    [ordered]@{
        name        = 'bili_content_stats'
        description = 'Read-only size and freshness of the optional content layer (<DataRoot>/content): item count, bytes, oldest/newest bvid folder, and a level (ok, notice >= 1 GB, warn >= 5 GB). Never prunes anything.'
        inputSchema = [ordered]@{
            type                 = 'object'
            additionalProperties = $false
            properties           = [ordered]@{}
            required             = @()
        }
    }
)

# --- protocol -----------------------------------------------------------------

function Send-Message {
    param($Message)
    try {
        $json = $Message | ConvertTo-Json -Depth 12 -Compress
        $script:Writer.WriteLine($json)
        $script:Writer.Flush()
        return $true
    }
    catch {
        Write-Diag ('cannot write response: ' + $_.Exception.Message)
        return $false
    }
}

function Send-Result {
    param($Id, $Result)
    return (Send-Message ([ordered]@{ jsonrpc = '2.0'; id = $Id; result = $Result }))
}

function Send-Error {
    param($Id, [int]$Code, [string]$ErrorMessage)
    return (Send-Message ([ordered]@{ jsonrpc = '2.0'; id = $Id; error = [ordered]@{ code = $Code; message = $ErrorMessage } }))
}

function Get-InitializeResult {
    param($Params)
    $requested = ''
    $pr = Get-ParamProperty $Params 'protocolVersion'
    if ($null -ne $pr -and $null -ne $pr.Value) { $requested = [string]$pr.Value }
    $supported = @('2024-11-05', '2025-03-26', '2025-06-18')
    $chosen = '2024-11-05'
    foreach ($s in $supported) { if ($s -eq $requested) { $chosen = $s } }
    return [ordered]@{
        protocolVersion = $chosen
        capabilities    = [ordered]@{ tools = [ordered]@{} }
        serverInfo      = [ordered]@{ name = 'bili-memory'; version = $script:Version }
    }
}

function Invoke-ToolsCall {
    param($Id, $Params)
    if ($null -eq $Params) {
        [void](Send-Error -Id $Id -Code -32602 -ErrorMessage 'tools/call requires params')
        return
    }
    $nameProp = Get-ParamProperty $Params 'name'
    if ($null -eq $nameProp -or [string]::IsNullOrWhiteSpace([string]$nameProp.Value)) {
        [void](Send-Error -Id $Id -Code -32602 -ErrorMessage 'tools/call requires a tool name')
        return
    }
    $toolName = [string]$nameProp.Value

    $toolArgs = $null
    $argProp = Get-ParamProperty $Params 'arguments'
    if ($null -ne $argProp) { $toolArgs = $argProp.Value }
    if ($null -ne $toolArgs -and -not ($toolArgs -is [System.Management.Automation.PSCustomObject])) {
        [void](Send-Error -Id $Id -Code -32602 -ErrorMessage 'tools/call arguments must be a JSON object')
        return
    }

    try {
        $result = Invoke-ToolCall $toolName $toolArgs
        [void](Send-Result $Id $result)
    }
    catch {
        $m = $_.Exception.Message
        if ($m -like 'PARAM:*') {
            [void](Send-Error -Id $Id -Code -32602 -ErrorMessage $m.Substring(6).Trim())
        }
        else {
            [void](Send-Error -Id $Id -Code -32603 -ErrorMessage ('internal error: ' + $m))
        }
    }
}

function Handle-Line {
    param([string]$Line)
    $msg = $null
    try { $msg = $Line | ConvertFrom-Json }
    catch {
        [void](Send-Error -Id $null -Code -32700 -ErrorMessage 'parse error: line is not valid JSON')
        return
    }
    if ($null -eq $msg) {
        [void](Send-Error -Id $null -Code -32600 -ErrorMessage 'invalid request')
        return
    }
    if ($msg -is [System.Array]) {
        # MCP 2025-06-18 dropped JSON-RPC batching; one object per line is the contract.
        [void](Send-Error -Id $null -Code -32600 -ErrorMessage 'batch requests are not supported; send one JSON object per line')
        return
    }

    $methodProp = Get-ParamProperty $msg 'method'
    if ($null -eq $methodProp -or [string]::IsNullOrWhiteSpace([string]$methodProp.Value)) {
        [void](Send-Error -Id $null -Code -32600 -ErrorMessage 'invalid request: missing method')
        return
    }
    $method = [string]$methodProp.Value

    $idProp = Get-ParamProperty $msg 'id'
    $hasId = ($null -ne $idProp)
    $msgId = $null
    if ($hasId) { $msgId = $idProp.Value }

    # Notifications get no reply, by spec. "notifications/initialized" is the one
    # every client sends right after initialize.
    if ($method -like 'notifications/*') { return }
    if (-not $hasId) { return }

    try {
        switch ($method) {
            'initialize' { [void](Send-Result $msgId (Get-InitializeResult $msg.params)); return }
            'ping' { [void](Send-Result $msgId ([ordered]@{})); return }
            'tools/list' { [void](Send-Result $msgId ([ordered]@{ tools = $script:Tools })); return }
            'tools/call' { Invoke-ToolsCall $msgId $msg.params; return }
            'resources/list' { [void](Send-Result $msgId ([ordered]@{ resources = @() })); return }
            'prompts/list' { [void](Send-Result $msgId ([ordered]@{ prompts = @() })); return }
        }
        [void](Send-Error -Id $msgId -Code -32601 -ErrorMessage ('method not found: ' + $method))
    }
    catch {
        [void](Send-Error -Id $msgId -Code -32603 -ErrorMessage ('internal error: ' + $_.Exception.Message))
    }
}

# --- main loop ----------------------------------------------------------------
Write-Diag ('ready. root=' + $script:Root + ' dataroot=' + $script:DataRoot + ' nocache=' + [string]$script:NoCache)

$running = $true
while ($running) {
    $line = $null
    try { $line = $script:Reader.ReadLine() }
    catch {
        Write-Diag ('stdin read failed: ' + $_.Exception.Message)
        break
    }
    if ($null -eq $line) { break }
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try { Handle-Line $line }
    catch {
        Write-Diag ('unhandled error: ' + $_.Exception.Message)
        $running = (Send-Error -Id $null -Code -32603 -ErrorMessage ('internal error: ' + $_.Exception.Message)) -eq $true
    }
}

try { $script:Writer.Flush() } catch { }
exit 0
