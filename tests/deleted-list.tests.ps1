#requires -version 5.1
<#
  Unit checks for the tray settings deleted/invalid list.
  Loads Get-DeletedItems out of settings-server.ps1 WITHOUT starting the server,
  then runs it against a synthetic master file. ASCII-only for PS 5.1 + Pester 3.4.
#>

$root = Split-Path -Parent $PSScriptRoot
$server = Join-Path $root 'scripts\settings-server.ps1'
$html = [System.IO.File]::ReadAllText((Join-Path $root 'scripts\ui\settings.html'), [System.Text.Encoding]::UTF8)

# Minimal stub used by Get-DeletedItems for reading the master/file lines.
function Read-LinesShared {
    param([string]$Path)
    return [System.IO.File]::ReadLines($Path, [System.Text.Encoding]::UTF8)
}

$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseInput(
    [System.IO.File]::ReadAllText($server, [System.Text.Encoding]::UTF8), [ref]$tokens, [ref]$parseErrors)
$fn = @($ast.FindAll({
    param($n)
    $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Get-DeletedItems'
}, $true))[0]
Invoke-Expression $fn.Extent.Text

$stamp = {
    param([double]$DaysAgo)
    return [DateTime]::Now.AddDays(-1 * $DaysAgo).ToString('yyyy-MM-dd HH:mm:ss')
}

$tmp = Join-Path $env:TEMP ('bili-deleted-test-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp -Force | Out-Null
$rows = @(
    [ordered]@{ bvid = 'K1'; title = 'Known recent'; upper = 'u'; folder = 'f'; invalid = $true; invalid_known = $true; invalid_since = (& $stamp 2); fav_time = 1; folder_id = 0 },
    [ordered]@{ bvid = 'U1'; title = 'Unknown recent false'; upper = 'u'; folder = 'f'; invalid = $true; invalid_known = $false; invalid_since = (& $stamp 1); fav_time = 2; folder_id = 0 },
    [ordered]@{ bvid = 'U2'; title = 'Unknown recent missing flag'; upper = 'u'; folder = 'f'; invalid = $true; invalid_since = (& $stamp 0.125); fav_time = 3; folder_id = 0 },
    [ordered]@{ bvid = 'K0'; title = 'Known old'; upper = 'u'; folder = 'f'; invalid = $true; invalid_known = $true; invalid_since = (& $stamp 60); fav_time = 4; folder_id = 0 },
    [ordered]@{ bvid = 'U0'; title = 'Unknown old'; upper = 'u'; folder = 'f'; invalid = $true; invalid_known = $false; invalid_since = (& $stamp 50); fav_time = 5; folder_id = 0 },
    [ordered]@{ bvid = 'U3'; title = 'Unknown no timestamp'; upper = 'u'; folder = 'f'; invalid = $true; invalid_known = $false; invalid_since = ''; fav_time = 6; folder_id = 0 },
    [ordered]@{ bvid = 'V1'; title = 'Valid video'; upper = 'u'; folder = 'f'; invalid = $false; invalid_known = $true; invalid_since = ''; fav_time = 7; folder_id = 0 }
)
$lines = @($rows | ForEach-Object { $_ | ConvertTo-Json -Compress })
[System.IO.File]::WriteAllLines((Join-Path $tmp 'master.jsonl'), $lines, (New-Object System.Text.UTF8Encoding($false)))

$DirFav = $tmp
$MasterFile = 'master.jsonl'
$DetailFile = Join-Path $tmp 'missing-details.jsonl'
$CoverDir = Join-Path $tmp 'missing-covers'

Describe 'tray deleted/invalid list window semantics' {
    It 'returns every invalid row whose recorded invalid_since falls in 30 days, including unknown actual time' {
        $r = Get-DeletedItems -Days 30 -Limit 5000
        $r.total | Should Be 3
        $r.unknown | Should Be 2
        @($r.items).Count | Should Be 3
        ((@($r.items | ForEach-Object { $_.bvid })) -join ',') | Should Be 'U2,U1,K1'
    }

    It 'keeps known flags on included rows without using them to hide fresh detections' {
        $r = Get-DeletedItems -Days 30 -Limit 5000
        ($r.items | Where-Object { $_.bvid -eq 'K1' }).known | Should Be $true
        ($r.items | Where-Object { $_.bvid -eq 'U1' }).known | Should Be $false
        ($r.items | Where-Object { $_.bvid -eq 'U2' }).known | Should Be $false
    }

    It 'filters a wider window on recorded time too, regardless of invalid_known' {
        $r = Get-DeletedItems -Days 90 -Limit 5000
        $r.total | Should Be 5
        $r.unknown | Should Be 3
        (($r.items | ForEach-Object { $_.bvid }) -contains 'U0') | Should Be $true
        (($r.items | ForEach-Object { $_.bvid }) -contains 'K0') | Should Be $true
        (($r.items | ForEach-Object { $_.bvid }) -contains 'U3') | Should Be $false
    }

    It 'includes rows with no recorded timestamp only in all-time and never counts valid rows' {
        $r = Get-DeletedItems -Days 0 -Limit 5000
        $r.total | Should Be 6
        $r.unknown | Should Be 4
        @($r.items).Count | Should Be 6
        (($r.items | ForEach-Object { $_.bvid }) -contains 'V1') | Should Be $false
        $r.items[-1].bvid | Should Be 'U3'
        $r.items[0].bvid | Should Be 'U2'
    }

    It 'sorts the settings deleted list by recorded time for every row, not known-first' {
        # ASCII-only structural checks (PS 5.1 reads BOM-less scripts as ANSI).
        $html.Contains('const ak = a.known ? 1 : 0') | Should Be $false
        $html.Contains('if (ak !== bk) return bk - ak;') | Should Be $false
        $html.Contains('const as = String(a.invalidSince ||') | Should Be $true
        $html.Contains('it.known ? T(') | Should Be $true
    }

    It 'rebuilds the deleted page header after the first load instead of keeping zero counts' {
        $html.Contains('const buildHead = () =>') | Should Be $true
        $html.IndexOf('const head = buildHead();') -gt $html.IndexOf('await loadDeleted(S.deletedRange)') | Should Be $true
    }
}

Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
