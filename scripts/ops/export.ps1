#requires -version 5.1
<#
  Export dynamics and follow groups as readable markdown.

  Reads  : <DataRoot>\<Dirs.Dynamic>\*.jsonl
           <DataRoot>\<Dirs.Follow>\groups.json + members.jsonl
  Writes : <OutDir>\dynamic-<stamp>.md, follows-<stamp>.md
  Default OutDir: <DataRoot>\<Dirs.Export>  (fallback "export")

  Usage:
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\ops\export.ps1 -What all
    ... -What dynamic -OutDir D:\tmp
#>
[CmdletBinding()]
param(
    [ValidateSet('dynamic', 'follows', 'all')]
    [string]$What = 'all',
    [string]$OutDir = ''
)
$ErrorActionPreference = 'Stop'
try {
    $script:OutEncoding = New-Object System.Text.UTF8Encoding($false)
    [Console]::OutputEncoding = $script:OutEncoding
    $OutputEncoding = $script:OutEncoding
} catch { }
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
$Cfg = [System.IO.File]::ReadAllText((Join-Path $Root 'config.json'), [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$DataRoot = [string]$Cfg.DataRoot
$utf8 = New-Object System.Text.UTF8Encoding($false)

function Get-CfgDir {
    param([string]$Key, [string]$Fallback)
    if ($Cfg.Dirs -and $Cfg.Dirs.PSObject.Properties[$Key] -and $Cfg.Dirs.$Key) { return [string]$Cfg.Dirs.$Key }
    return $Fallback
}

$DynDir = Join-Path $DataRoot (Get-CfgDir 'Dynamic' 'dynamic')
$FolDir = Join-Path $DataRoot (Get-CfgDir 'Follow' 'follows')
if (-not $OutDir) { $OutDir = Join-Path $DataRoot (Get-CfgDir 'Export' 'export') }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmm'
$written = New-Object System.Collections.ArrayList

function Read-JsonLines {
    param([string]$Path)
    $list = New-Object System.Collections.ArrayList
    if (-not (Test-Path $Path)) { return $list }
    foreach ($line in [System.IO.File]::ReadAllLines($Path, [System.Text.Encoding]::UTF8)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { [void]$list.Add(($line | ConvertFrom-Json)) } catch { }
    }
    return $list
}
function Esc-Cell([string]$s) { return ($s -replace '\|', '\|') }

if ($What -eq 'dynamic' -or $What -eq 'all') {
    $rows = New-Object System.Collections.ArrayList
    if (Test-Path $DynDir) {
        foreach ($f in @(Get-ChildItem $DynDir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue)) {
            foreach ($o in (Read-JsonLines $f.FullName)) { [void]$rows.Add($o) }
        }
    }
    $rows = @($rows | Sort-Object { [string]$_.pub_time })
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# Dynamics export (' + $stamp + ')')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Rows: ' + $rows.Count)
    [void]$sb.AppendLine('')
    $byDay = @($rows | Group-Object { if (([string]$_.pub_time).Length -ge 10) { ([string]$_.pub_time).Substring(0, 10) } else { 'unknown' } })
    foreach ($g in $byDay) {
        [void]$sb.AppendLine('## ' + $g.Name + ' (' + $g.Count + ')')
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('| time | up | title | url |')
        [void]$sb.AppendLine('|---|---|---|---|')
        foreach ($r in @($g.Group | Sort-Object { [string]$_.pub_time })) {
            [void]$sb.AppendLine('| ' + [string]$r.pub_time + ' | ' + (Esc-Cell ([string]$r.uname)) + ' | ' + (Esc-Cell ([string]$r.title)) + ' | ' + [string]$r.url + ' |')
        }
        [void]$sb.AppendLine('')
    }
    $out = Join-Path $OutDir ('dynamic-' + $stamp + '.md')
    [System.IO.File]::WriteAllText($out, $sb.ToString(), $utf8)
    [void]$written.Add($out)
    Write-Host ('dynamic: ' + $rows.Count + ' row(s) -> ' + $out)
}

if ($What -eq 'follows' -or $What -eq 'all') {
    $groups = @()
    $gp = Join-Path $FolDir 'groups.json'
    if (Test-Path $gp) {
        $rawGroups = [System.IO.File]::ReadAllText($gp, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $groups = @($rawGroups)
    }
    $members = @(Read-JsonLines (Join-Path $FolDir 'members.jsonl'))
    $byTag = @{}
    foreach ($m in $members) {
        $t = [string]$m.tagid
        if (-not $byTag.ContainsKey($t)) { $byTag[$t] = New-Object System.Collections.ArrayList }
        [void]$byTag[$t].Add($m)
    }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# Follow groups export (' + $stamp + ')')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('Members: ' + $members.Count + ', groups: ' + $groups.Count)
    [void]$sb.AppendLine('')
    foreach ($g in $groups) {
        $t = [string]$g.tagid
        $list = @()
        if ($byTag.ContainsKey($t)) { $list = @($byTag[$t]) }
        [void]$sb.AppendLine('## ' + [string]$g.name + ' (tagid ' + $t + ', ' + $g.count + ')')
        [void]$sb.AppendLine('')
        if ($list.Count -eq 0) {
            [void]$sb.AppendLine('(no member rows stored)')
            [void]$sb.AppendLine('')
            continue
        }
        [void]$sb.AppendLine('| mid | name | sign |')
        [void]$sb.AppendLine('|---|---|---|')
        foreach ($m in $list) {
            [void]$sb.AppendLine('| ' + [string]$m.mid + ' | ' + (Esc-Cell ([string]$m.uname)) + ' | ' + (Esc-Cell ([string]$m.sign)) + ' |')
        }
        [void]$sb.AppendLine('')
    }
    $out = Join-Path $OutDir ('follows-' + $stamp + '.md')
    [System.IO.File]::WriteAllText($out, $sb.ToString(), $utf8)
    [void]$written.Add($out)
    Write-Host ('follows: ' + $members.Count + ' member(s), ' + $groups.Count + ' group(s) -> ' + $out)
}

Write-Host ('out dir: ' + $OutDir)
exit 0
