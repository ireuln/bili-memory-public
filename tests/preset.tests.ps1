#requires -version 5.1
<#
  Behaviour tests for preset.ps1 (fav-folder-audit + weekly-topics + up-profile + collection-audit).
  Fixtures are plain ASCII and live under $env:TEMP; no real archive or network.
  up-profile tests pass their own config via -ConfigFile (WatchUps fixture), so
  they do not depend on the local config.json.
  Output files are written OUTSIDE the fixture DataRoot on purpose: the preset
  refuses to write anywhere inside DataRoot.
#>

$root = Split-Path -Parent $PSScriptRoot
$preset = Join-Path $root 'scripts\ai\preset.ps1'
$tmp = Join-Path $env:TEMP ('bili-preset-' + [guid]::NewGuid().ToString('N'))
$dataRoot = Join-Path $tmp 'data'
$favOut = Join-Path $tmp 'fav-out.json'
$wkOut = Join-Path $tmp 'weekly-out.json'

function Write-JsonlFile {
    param([string]$Path, $Rows)
    $lines = @()
    foreach ($r in $Rows) { $lines += ($r | ConvertTo-Json -Depth 6 -Compress) }
    [System.IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-Ts {
    param([int]$Month, [int]$Day, [int]$Hour = 0)
    $o = [DateTimeOffset]::new(2026, $Month, $Day, $Hour, 0, 0, [TimeSpan]::FromHours(8))
    return [long]$o.ToUnixTimeSeconds()
}

function New-FixtureRow {
    param(
        [int]$FolderId, [string]$Folder, $Folders, [string]$Bvid, [long]$Aid,
        [string]$Title, [int]$Duration, [long]$FavTime,
        [bool]$Invalid, [string]$InvalidSince = '', $InvalidKnown = $false,
        $Play = $null, $FavCount = $null, [string]$StatsAt = ''
    )
    return [ordered]@{
        folder_id = $FolderId; folder = $Folder; folders = $Folders
        bvid = $Bvid; aid = $Aid; type = 2; title = $Title; upper = 'up'; upper_mid = 1
        duration = $Duration; pubtime = $FavTime; fav_time = $FavTime; attr = 0
        invalid = $Invalid; first_seen = '2026-12-01 00:00:00'; last_seen = '2026-12-01 00:00:00'
        invalid_since = $InvalidSince; invalid_known = $InvalidKnown
        intro = ''; link = ''; cover = ''
        play = $Play; danmaku = 0; fav_count = $FavCount; stats_at = $StatsAt
    }
}

# ---- fixture: favourites master (7 rows, 3 folders, 2 multi-folder rows) ----
$recent = Get-Ts 12 20
$old = 1577808000   # 2020-01-01 00:00:00 +08:00
$statsAt = '2026-12-20 00:00:00'
$favRows = @(
    (New-FixtureRow 11 'FolderA' @('FolderA') 'BV1' 1 'Bad video one' 100 $recent $true '2026-12-01 00:00:00' $true),
    (New-FixtureRow 11 'FolderA' @('FolderA') 'BV2' 2 'Short low play' 20 $recent $false '' $false 500 2 $statsAt),
    (New-FixtureRow 11 'FolderA' @('FolderA') 'BV3' 3 'Healthy video' 300 $recent $false '' $false 5000 200 $statsAt),
    (New-FixtureRow 11 'FolderA' @('FolderA') 'BV4' 4 'Bad video two' 100 $recent $true '2026-12-10 00:00:00' $false),
    (New-FixtureRow 22 'FolderB' @('FolderB', 'FolderA') 'BV5' 5 'Cross listed low' 10 $recent $false '' $false 100 0 $statsAt),
    (New-FixtureRow 22 'FolderB' @('FolderB', 'FolderC') 'BV6' 6 'Old bad in two' 100 $old $true '2026-11-01 00:00:00' $false),
    (New-FixtureRow 33 'FolderC' $null 'BV7' 7 'Old healthy' 400 $old $false '' $false 9000 300 $statsAt)
)

# ---- fixture: history (month files + a sibling watch-later file that must be ignored) ----
function New-HistoryRow {
    param([string]$Bvid, [long]$Aid, [string]$Tag, [string]$Title, [long]$ViewAt, $Completion,
          $Progress = 60, $Duration = 120)
    return [ordered]@{
        view_at = $ViewAt; bvid = $Bvid; aid = $Aid; title = $Title; author = 'author'
        author_mid = 1; tag = $Tag; duration = $Duration; progress = $Progress; is_finish = 0
        completion = $Completion; completed = $false; videos = 1; business = 'archive'
    }
}
$curRows = @(
    (New-HistoryRow 'BV1' 1 'Game' 'Alpha game update' (Get-Ts 12 20 10) 0.5),
    (New-HistoryRow 'BV1' 1 'Game' 'Alpha game update' (Get-Ts 12 21 10) 0.8),
    (New-HistoryRow 'BV2' 2 'Game' 'Alpha game patch' (Get-Ts 12 22 10) $null),
    (New-HistoryRow 'BV3' 3 '' 'Random music video' (Get-Ts 12 23 10) 0),
    (New-HistoryRow '' 555 'Tech' 'AI paper' (Get-Ts 12 24 10) 1.0),
    (New-HistoryRow 'BV7' 7 'Other' 'Other topic' (Get-Ts 12 18 0) 0.4)
)
$decRows = @(
    (New-HistoryRow 'BVX' 9 'Game' 'At exclusive upper bound' (Get-Ts 12 25 0) 0.5)
)
$novRows = @(
    (New-HistoryRow 'BV5' 5 'Game' 'Alpha previous game' (Get-Ts 12 15 10) 0.6),
    (New-HistoryRow 'BV6' 6 'Tech' 'Old tech talk' (Get-Ts 12 14 10) 0.6)
)
$laterRows = @(
    [ordered]@{ bvid = 'BV9'; title = 'watch later sibling'; added_at = 1766000000 },
    [ordered]@{ bvid = 'BV10'; title = 'watch later sibling 2'; added_at = 1766000001 }
)

$favDir = Join-Path $dataRoot 'fav'
$histDir = Join-Path $dataRoot 'hist'
New-Item -ItemType Directory -Path $favDir -Force | Out-Null
New-Item -ItemType Directory -Path $histDir -Force | Out-Null
Write-JsonlFile (Join-Path $favDir 'fav.jsonl') $favRows
# 2026-12.jsonl: six in-window rows, the exclusive upper-bound decoy, the two
# previous-window rows. 2026-11.jsonl carries one older out-of-window row.
Write-JsonlFile (Join-Path $histDir '2026-12.jsonl') (@($curRows) + @($decRows) + @($novRows))
Write-JsonlFile (Join-Path $histDir '2026-11.jsonl') @(
    (New-HistoryRow 'BVOLD' 8 'Game' 'Very old game talk' (Get-Ts 11 20 10) 0.6)
)
# Non-month siblings must be ignored (they have no view_at at all).
Write-JsonlFile (Join-Path $histDir 'nov.jsonl') $novRows
Write-JsonlFile (Join-Path $histDir 'watchlater.jsonl') $laterRows

$favNow = '2026-12-25T01:00:00+08:00'
$wkNow = '2026-12-25T00:00:00+08:00'

Describe 'preset.ps1 fav-folder-audit' {
    It 'produces the schema envelope and reconciles row vs membership totals' {
        $null = & $preset -Preset fav-folder-audit -DataRoot $dataRoot -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Now $favNow -OutFile $favOut
        Test-Path -LiteralPath $favOut | Should Be $true
        $o = [System.IO.File]::ReadAllText($favOut, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $o.schema | Should Be 'bili-preset/0.1'
        $o.preset | Should Be 'fav-folder-audit'
        $o.generatedAt | Should Be $favNow
        $o.denominator.unit | Should Be 'video-key'
        [int]$o.denominator.keyFallbackRows | Should Be 0
        $o.dataAsOf.heat | Should Be '2026-12-20T00:00:00+08:00'
        $s = $o.summary
        [int]$s.folders | Should Be 3
        [int]$s.returned | Should Be 3
        [int]$s.rawRows | Should Be 7
        [int]$s.distinctBvid | Should Be 7
        [int]$s.invalid | Should Be 3
        [int]$s.invalidMembership | Should Be 4
        [int]$s.invalidTimeKnown | Should Be 1
        [int]$s.invalidTimeUnknown | Should Be 2
        [int]$s.multiFolderRows | Should Be 2
        [int]$s.membershipTotal | Should Be 9
        [int]$s.staleFolders | Should Be 1
        [int]$s.lowQualityProxy | Should Be 2
        [int]$s.lowQualityProxyMembership | Should Be 3
        [int]$s.statsMissingRows | Should Be 3
        [int]$s.staleDays | Should Be 180
        @($o.missing).Count | Should Be 3
    }

    It 'computes per-folder membership counts, staleness, lq proxies and samples' {
        $o = [System.IO.File]::ReadAllText($favOut, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $items = @($o.items)
        $a = @($items | Where-Object { $_.folder -eq 'FolderA' })[0]
        $b = @($items | Where-Object { $_.folder -eq 'FolderB' })[0]
        $c = @($items | Where-Object { $_.folder -eq 'FolderC' })[0]

        [int]$a.videos | Should Be 5
        [int]$a.primaryRows | Should Be 4
        [int]$a.invalid | Should Be 2
        [int]$a.invalidTimeKnown | Should Be 1
        [int]$a.invalidTimeUnknown | Should Be 1
        [int]$a.lowQualityProxy | Should Be 2
        [int]$a.daysSinceLatestFav | Should Be 5
        $a.stale | Should Be $false
        # known invalid only: BV1 (2026-12-01); unknown BV4 (2026-12-10) is NOT a removal time
        $a.latestInvalidAt | Should Be '2026-12-01T00:00:00+08:00'
        [int]$a.daysSinceLatestInvalid | Should Be 24
        $a.latestInvalidObservedAt | Should Be '2026-12-10T00:00:00+08:00'
        [int]$a.daysSinceLatestInvalidObserved | Should Be 15
        @($a.sources).Count | Should Be 1
        (@($a.suggestedActions) -contains 'review-invalid') | Should Be $true
        (@($a.suggestedActions) -contains 'review-low-quality') | Should Be $true
        $firstSample = @($a.cleanupSamples)[0]
        (@($firstSample.reasons) -contains 'invalid') | Should Be $true
        $firstSample.action | Should Be 'cancel-favorite'
        @($a.cleanupSamples).Count | Should BeLessThan 6

        [int]$b.videos | Should Be 2
        [int]$b.invalid | Should Be 1
        [int]$b.lowQualityProxy | Should Be 1
        $b.stale | Should Be $false
        # FolderB only has an unknown invalid (BV6): removal estimate must be null
        $b.latestInvalidAt | Should Be $null
        $b.daysSinceLatestInvalid | Should Be $null
        $b.latestInvalidObservedAt | Should Be '2026-11-01T00:00:00+08:00'
        [int]$b.daysSinceLatestInvalidObserved | Should Be 54

        [int]$c.videos | Should Be 2
        [int]$c.primaryRows | Should Be 1
        [int]$c.invalid | Should Be 1
        [int]$c.lowQualityProxy | Should Be 0
        $c.stale | Should Be $true
        $c.latestInvalidAt | Should Be $null
        $c.latestInvalidObservedAt | Should Be '2026-11-01T00:00:00+08:00'
        (@($c.suggestedActions) -contains 'review-folder-staleness') | Should Be $true
    }

    It 'honours an exact folder filter and keeps summary totals global' {
        $one = Join-Path $tmp 'fav-one.json'
        $null = & $preset -Preset fav-folder-audit -DataRoot $dataRoot -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Now $favNow -Folder 'FolderC' -OutFile $one
        $o = [System.IO.File]::ReadAllText($one, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        @($o.items).Count | Should Be 1
        $o.items[0].folder | Should Be 'FolderC'
        [int]$o.summary.folders | Should Be 3
        [int]$o.summary.returned | Should Be 1
        [int]$o.summary.rawRows | Should Be 7
        # folderCapacity.affected is global, not affected by -Folder
        $cap = @($o.missing | Where-Object { $_.field -eq 'folderCapacity' })[0]
        [int]$cap.affected | Should Be 3
    }

    It 'is deterministic for a pinned clock and can atomically overwrite its own output' {
        $h1 = (Get-FileHash -LiteralPath $favOut).Hash
        $again = Join-Path $tmp 'fav-out-2.json'
        $null = & $preset -Preset fav-folder-audit -DataRoot $dataRoot -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Now $favNow -OutFile $favOut
        (Get-FileHash -LiteralPath $favOut).Hash | Should Be $h1
        $null = & $preset -Preset fav-folder-audit -DataRoot $dataRoot -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Now $favNow -OutFile $again
        (Get-FileHash -LiteralPath $favOut).Hash | Should Be (Get-FileHash -LiteralPath $again).Hash
    }
}

Describe 'preset.ps1 weekly-topics' {
    It 'uses a half-open window and reports both denominators' {
        $null = & $preset -Preset weekly-topics -DataRoot $dataRoot -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Window '7d' -Now $wkNow -OutFile $wkOut
        Test-Path -LiteralPath $wkOut | Should Be $true
        $o = [System.IO.File]::ReadAllText($wkOut, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $o.schema | Should Be 'bili-preset/0.1'
        $o.preset | Should Be 'weekly-topics'
        $o.window.from | Should Be '2026-12-18T00:00:00+08:00'
        $o.window.to | Should Be '2026-12-25T00:00:00+08:00'
        $o.denominator.unit | Should Be 'video-key'
        [int]$o.denominator.keyFallbackRows | Should Be 1
        [int]$o.denominator.rawRows | Should Be 6
        [int]$o.denominator.afterDedup | Should Be 5
        [int]$o.denominator.prevRawRows | Should Be 2
        [int]$o.denominator.prevAfterDedup | Should Be 2
        [int]$o.summary.rawRows | Should Be 6
        [int]$o.summary.afterDedup | Should Be 5
        [int]$o.summary.distinctPartitions | Should Be 4
        [int]$o.summary.activePartitions | Should Be 4
        [int]$o.summary.droppedPartitions | Should Be 0
        [int]$o.summary.multiTagVideos | Should Be 0
        [int]$o.summary.missingMonths | Should Be 0
        [int]$o.summary.returned | Should Be 4
        [int]$o.summary.untaggedVideos | Should Be 1
        # sum of distinct videos over all returned partitions equals afterDedup (no overlap here)
        $sum = 0
        foreach ($it in @($o.items)) { $sum += [int]$it.videos }
        $sum | Should Be 5
    }

    It 'groups by tag, compares the previous window and explains examples' {
        $o = [System.IO.File]::ReadAllText($wkOut, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $items = @($o.items)
        $game = @($items | Where-Object { $_.tag -eq 'Game' })[0]
        [int]$game.videos | Should Be 2
        [int]$game.rawRows | Should Be 3
        $game.trend | Should Be 'up'
        [double]$game.share | Should Be 0.4
        $game.keywords.Count | Should BeGreaterThan 0
        $alpha = @($game.keywords | Where-Object { $_.term -eq 'alpha' })[0]
        [int]$alpha.videos | Should Be 2
        @($game.examples).Count | Should Be 2
        $game.examples[0].bvid | Should Be 'BV1'
        [int]$game.examples[0].views | Should Be 2
        $game.examples[0].url | Should Be 'https://www.bilibili.com/video/BV1'

        $tech = @($items | Where-Object { $_.tag -eq 'Tech' })[0]
        [int]$tech.videos | Should Be 1
        [int]$tech.prevVideos | Should Be 1
        $tech.trend | Should Be 'flat'
        $tech.examples[0].url | Should Be 'https://www.bilibili.com/video/av555'

        $other = @($items | Where-Object { $_.tag -eq 'Other' })[0]
        [int]$other.videos | Should Be 1
        [int]$other.prevVideos | Should Be 0
        $other.trend | Should Be 'new'

        $empty = @($items | Where-Object { $_.tag -eq '<empty>' })[0]
        [int]$empty.videos | Should Be 1
        $empty.isUntagged | Should Be $true
        [double]$empty.share | Should Be 0.2
    }

    It 'records missing tag/completion counts and ignores sibling non-month files' {
        $o = [System.IO.File]::ReadAllText($wkOut, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $tagMiss = @($o.missing | Where-Object { $_.field -eq 'tag' })[0]
        [int]$tagMiss.affected | Should Be 1
        # BV2 has completion=null but progress 60 / duration 120 -> derived 0.5, so nothing is missing
        @($o.missing | Where-Object { $_.field -eq 'completion' }).Count | Should Be 0
        [int]$o.summary.derivedCompletionRows | Should Be 1
        (@($o.warnings) -join ' | ') | Should Not Match 'skipped'
        [int]$o.summary.historyTotalRows | Should Be 10
        [int]$o.summary.missingMonths | Should Be 0
    }
}

Describe 'preset.ps1 review regressions: fav edge cases' {
    $edgeRoot = Join-Path $tmp 'edge'
    $edgeData = Join-Path $edgeRoot 'data'
    $edgeFavDir = Join-Path $edgeData 'fav'
    New-Item -ItemType Directory -Path $edgeFavDir -Force | Out-Null
    $edgeFavOut = Join-Path $edgeRoot 'fav-edge.json'
    $edgeStats = '2026-12-20 00:00:00'
    $edgeRows = @(
        # duplicate bvid row (same folder) with two known invalid_since values
        (New-FixtureRow 1 'F1' $null 'BVdup' 1 'Dup first' 20 $recent $true '2026-12-05 00:00:00' $true 500 1 $edgeStats),
        (New-FixtureRow 1 'F1' $null 'BVdup' 1 'Dup second' 300 $recent $true '2026-12-09 00:00:00' $true 50000 5000 $edgeStats),
        # stats_at present, fav_count null: low ratio must NOT be evaluated (only 1 of 3 proxies fires)
        (New-FixtureRow 1 'F1' $null 'BVnullfav' 2 'Null fav count' 300 $recent $false '' $null 500 $null $edgeStats),
        # fav_time 0 -> missing recency source for this row (masked by the other F2 row)
        (New-FixtureRow 2 'F2' $null 'BVgood' 3 'Good but no fav time' 300 0 $false '' $null 50000 5000 $edgeStats),
        # invalid_known=true but unparseable invalid_since -> known count, null date
        (New-FixtureRow 2 'F2' $null 'BVbadDate' 4 'Bad date' 300 $recent $true 'not-a-date' $true 50000 5000 $edgeStats)
    )
    Write-JsonlFile (Join-Path $edgeFavDir 'fav.jsonl') $edgeRows

    It 'dedupes counters, ignores fav_count null, tolerates bad dates and missing fav_time' {
        $null = & $preset -Preset fav-folder-audit -DataRoot $edgeData -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Now $favNow -OutFile $edgeFavOut
        Test-Path -LiteralPath $edgeFavOut | Should Be $true
        $o = [System.IO.File]::ReadAllText($edgeFavOut, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $s = $o.summary
        [int]$s.rawRows | Should Be 5
        [int]$s.distinctBvid | Should Be 4
        [int]$s.invalid | Should Be 2
        [double]$s.invalidRate | Should Be 0.5
        [int]$s.invalidTimeKnown | Should Be 2
        [int]$s.invalidTimeUnknown | Should Be 0
        [int]$s.invalidMembership | Should Be 2
        [int]$s.membershipTotal | Should Be 4
        [int]$s.multiFolderRows | Should Be 0
        [int]$s.lowQualityProxy | Should Be 1
        [int]$s.lowQualityProxyMembership | Should Be 1
        [int]$s.statsMissingRows | Should Be 0
        [int]$s.favTimeMissingRows | Should Be 1
        [int]$s.staleFolders | Should Be 0
        $o.dataAsOf.heat | Should Be '2026-12-20T00:00:00+08:00'
        $o.dataAsOf.fav | Should Be '2026-12-20T00:00:00+08:00'
        $ft = @($o.missing | Where-Object { $_.field -eq 'favTime' })[0]
        [int]$ft.affected | Should Be 1

        $f1 = @($o.items | Where-Object { $_.folder -eq 'F1' })[0]
        $f2 = @($o.items | Where-Object { $_.folder -eq 'F2' })[0]
        [int]$f1.videos | Should Be 2
        [int]$f1.invalid | Should Be 1
        [int]$f1.invalidTimeKnown | Should Be 1
        [int]$f1.lowQualityProxy | Should Be 1
        $f1.latestInvalidAt | Should Be '2026-12-09T00:00:00+08:00'
        [int]$f1.daysSinceLatestInvalid | Should Be 16
        [int]$f1.qualityProxyCounts.shortDuration | Should Be 1
        [int]$f1.qualityProxyCounts.lowPlay | Should Be 2
        [int]$f1.qualityProxyCounts.lowFavRatio | Should Be 1

        [int]$f2.videos | Should Be 2
        [int]$f2.invalid | Should Be 1
        [int]$f2.invalidTimeKnown | Should Be 1
        [int]$f2.lowQualityProxy | Should Be 0
        $f2.latestInvalidAt | Should Be $null
        $f2.daysSinceLatestInvalid | Should Be $null
        $f2.latestInvalidObservedAt | Should Be $null
        $f2.daysSinceLatestInvalidObserved | Should Be $null
        $f2.daysSinceLatestFav | Should Not Be $null
        [int]$f2.daysSinceLatestFav | Should Be 5
        $f2.stale | Should Be $false
        @($f2.suggestedActions) -join ',' | Should Be 'review-invalid'
        [int]$f2.qualityProxyCounts.lowFavRatio | Should Be 0
    }
}

Describe 'preset.ps1 review regressions: weekly edge cases' {
    $edgeRoot2 = Join-Path $tmp 'edge2'
    $edgeData2 = Join-Path $edgeRoot2 'data'
    $edgeHistDir = Join-Path $edgeData2 'hist'
    New-Item -ItemType Directory -Path $edgeHistDir -Force | Out-Null
    $edgeWkOut = Join-Path $edgeRoot2 'weekly-edge.json'
    $curEdge = @(
        (New-HistoryRow 'BVabc' 1 'Game' 'Case one' (Get-Ts 12 5 10) 0.5),
        # duplicate BVabc row with completion null but progress>0 -> derived 0.5
        (New-HistoryRow 'BVabc' 1 'Game' 'Case one' (Get-Ts 12 6 10) $null 30 60),
        # case-different key: must stay distinct from BVabc
        (New-HistoryRow 'BVABC' 2 'Game' 'Case two' (Get-Ts 12 5 11) $null 30 60),
        (New-HistoryRow 'BV1' 3 'Tech' 'AI thing' (Get-Ts 12 7 10) 0.8),
        # completion null and progress 0 -> not derivable -> missing
        (New-HistoryRow 'BV2' 4 'Other' 'Odd one' (Get-Ts 12 8 10) $null 0 60),
        # same key under a second tag -> multi-tag overlap
        (New-HistoryRow 'BV1' 3 'Mixed' 'AI thing mix' (Get-Ts 12 9 10) 0.8),
        [ordered]@{ view_at = 'garbage'; bvid = 'BVbad'; aid = 5; title = 'bad view time'; author = 'author'; author_mid = 1; tag = 'Game'; duration = 60; progress = 30; is_finish = 0; completion = 0.5; completed = $false; videos = 1; business = 'archive' }
    )
    # Previous equal-length window lands in October; rows are stored in the October file.
    # 2026-11.jsonl is deliberately absent -> history.months missing must report it.
    Write-JsonlFile (Join-Path $edgeHistDir '2026-12.jsonl') $curEdge
    Write-JsonlFile (Join-Path $edgeHistDir '2026-10.jsonl') @(
        (New-HistoryRow 'BVp1' 101 'DroppedTag' 'Previous alpha' (Get-Ts 11 1 10) 0.5),
        (New-HistoryRow 'BVp2' 102 'DroppedTag' 'Previous beta' (Get-Ts 11 2 10) 0.5),
        (New-HistoryRow 'BVp3' 103 'Game' 'Old game talk' (Get-Ts 11 3 10) 0.5)
    )

    It 'derives completion, keeps case-sensitive keys, reports overlap and dropped tags and missing months' {
        $null = & $preset -Preset weekly-topics -DataRoot $edgeData2 -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Window '2026-11-15T00:00:00..2026-12-20T00:00:00' -Now '2026-12-25T00:00:00+08:00' -Top 20 -OutFile $edgeWkOut
        Test-Path -LiteralPath $edgeWkOut | Should Be $true
        $o = [System.IO.File]::ReadAllText($edgeWkOut, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $s = $o.summary
        [int]$s.rawRows | Should Be 6
        [int]$s.afterDedup | Should Be 4
        [int]$s.prevRawRows | Should Be 3
        [int]$s.prevAfterDedup | Should Be 3
        [int]$s.historyTotalRows | Should Be 9
        [int]$s.distinctPartitions | Should Be 5
        [int]$s.activePartitions | Should Be 4
        [int]$s.droppedPartitions | Should Be 1
        [int]$s.droppedPrevVideos | Should Be 2
        [int]$s.returned | Should Be 5
        [int]$s.multiTagVideos | Should Be 1
        [int]$s.derivedCompletionRows | Should Be 2
        [double]$s.completionCoverage | Should Be 0.8333
        [int]$s.missingMonths | Should Be 1
        $s.topTag | Should Be 'Game'
        [int]$s.topVideos | Should Be 2
        [int]$o.denominator.keyFallbackRows | Should Be 0
        $o.dataAsOf.history | Should Be '2026-12-09T10:00:00+08:00'

        $items = @($o.items)
        $game = @($items | Where-Object { $_.tag -eq 'Game' })[0]
        [int]$game.videos | Should Be 2
        [int]$game.rawRows | Should Be 3
        [int]$game.prevVideos | Should Be 1
        $game.trend | Should Be 'up'
        [double]$game.avgCompletion | Should Be 0.5
        [int]$game.completionRows | Should Be 3
        [double]$game.share | Should Be 0.5
        @($game.examples).Count | Should Be 2
        $game.examples[0].bvid | Should Be 'BVabc'
        [int]$game.examples[0].views | Should Be 2
        ([string]($game.examples | ForEach-Object { $_.bvid })) | Should Match 'BVABC'

        $other = @($items | Where-Object { $_.tag -eq 'Other' })[0]
        [int]$other.videos | Should Be 1
        $other.avgCompletion | Should Be $null
        [int]$other.completionRows | Should Be 0

        $dropped = @($items | Where-Object { $_.tag -eq 'DroppedTag' })[0]
        [int]$dropped.videos | Should Be 0
        [int]$dropped.rawRows | Should Be 0
        [int]$dropped.prevVideos | Should Be 2
        [int]$dropped.deltaVideos | Should Be -2
        [double]$dropped.deltaPct | Should Be -100
        $dropped.trend | Should Be 'dropped'
        $dropped.avgCompletion | Should Be $null
        @($dropped.keywords).Count | Should Be 0
        @($dropped.examples).Count | Should Be 0
        [double]$dropped.share | Should Be 0

        $mm = @($o.missing | Where-Object { $_.field -eq 'history.months' })[0]
        [int]$mm.affected | Should Be 1
        @($mm.months)[0] | Should Be '2026-11'
        $cm = @($o.missing | Where-Object { $_.field -eq 'completion' })[0]
        [int]$cm.affected | Should Be 1
        (@($o.missing | Where-Object { $_.field -eq 'tag' })).Count | Should Be 0
        (@($o.warnings) -join ' | ') | Should Match 'malformed/skipped json lines: 1'
        (@($o.warnings) -join ' | ') | Should Match 'trend=dropped'
        (@($o.warnings) -join ' | ') | Should Match 'more than one partition'
    }
}

# ============================================================================
#  up-profile fixture: follows + history + favorites + dynamics + uploads + articles
# ============================================================================
function New-UpHistRow {
    param([long]$AuthorMid, [string]$Author, [string]$Bvid, [long]$Aid, [string]$Tag, [long]$ViewAt, $Completion, [int]$Progress = 0, [int]$Duration = 120)
    return [ordered]@{
        view_at = $ViewAt; bvid = $Bvid; aid = $Aid; title = ('t-' + $Bvid + '-' + $Tag); author = $Author
        author_mid = $AuthorMid; tag = $Tag; duration = $Duration; progress = $Progress; is_finish = 0
        completion = $Completion; completed = $false; videos = 1; business = 'archive'
    }
}
function New-UpFavRow {
    param([long]$UpperMid, [string]$Upper, [string]$Bvid, [long]$Aid, [string]$Folder, $Folders, [long]$FavTime, [bool]$Invalid)
    return [ordered]@{
        folder_id = 1; folder = $Folder; folders = $Folders; bvid = $Bvid; aid = $Aid; type = 2
        title = ('fav ' + $Bvid); upper = $Upper; upper_mid = $UpperMid; duration = 300; pubtime = $FavTime
        fav_time = $FavTime; attr = 0; invalid = $Invalid; first_seen = '2026-12-01 00:00:00'; last_seen = '2026-12-01 00:00:00'
        invalid_since = ''; invalid_known = $false; intro = ''; link = ''; cover = ''
        play = 1000; danmaku = 1; fav_count = 10; stats_at = '2026-12-20 00:00:00'
    }
}

$upRoot = Join-Path $tmp 'up'
$upData = Join-Path $upRoot 'data'
$upFollow = Join-Path $upData 'follows'
$upHist = Join-Path $upData 'hist'
$upFav = Join-Path $upData 'fav'
$upDyn = Join-Path $upData 'dynamics'
$upPosts = Join-Path $upData 'upupdates'
$upExport = Join-Path $upData 'export\articles\alpha'
foreach ($d in @($upFollow, $upHist, $upFav, $upDyn, $upPosts, $upExport)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }

$upNow = '2026-12-25T00:00:00+08:00'
$upOut = Join-Path $upRoot 'up-101.json'
$upCfg = Join-Path $upRoot 'config.json'
[System.IO.File]::WriteAllText($upCfg, '{"WatchUps":[{"mid":"8272905","name":"TrackedUP","enabled":true}]}', (New-Object System.Text.UTF8Encoding($false)))
$upCommon = @{ DataRoot = $upData; FavDir = 'fav'; HistoryDir = 'hist'; MasterFile = 'fav.jsonl'; FollowDir = 'follows'; DynamicDir = 'dynamics'; WatchUpDir = 'upupdates'; ExportDir = 'export'; ConfigFile = $upCfg; Now = $upNow }

$ftOld = Get-Ts 11 1 12
$ftNew = Get-Ts 12 1 0
Write-JsonlFile (Join-Path $upFollow 'members.jsonl') @(
    [ordered]@{ tagid = -10; tag = 'Special'; mid = 101; uname = 'AlphaUP'; follow_time = $ftOld },
    [ordered]@{ tagid = 42; tag = 'Games'; mid = 101; uname = 'AlphaUP'; follow_time = $ftNew },
    [ordered]@{ tagid = 5; tag = 'Other'; mid = 202; uname = 'BetaUP'; follow_time = '' },
    [ordered]@{ tagid = 5; tag = 'Other'; mid = 203; uname = 'AlphaUP'; follow_time = '' }
)
$upDec = @(
    (New-UpHistRow 101 'AlphaUP' 'BV1ALPHA0001' 1 'Game' (Get-Ts 12 20 10) 0.5 60 120),
    (New-UpHistRow 101 'AlphaUP' 'BV1ALPHA0001' 1 'Game' (Get-Ts 12 21 10) 0.8 96 120),
    (New-UpHistRow 101 'AlphaUP' 'BV1ALPHA0002' 2 'Game' (Get-Ts 12 22 10) $null 60 120),
    (New-UpHistRow 101 'AlphaUP' 'BV1ALPHA0003' 3 '' (Get-Ts 12 23 10) 0 0 120),
    (New-UpHistRow 101 'AlphaUP' 'BV1ALPHA0004' 4 'Tech' (Get-Ts 12 24 10) 1.0 120 120),
    (New-UpHistRow 101 'AlphaUP' 'BV1ALPHA0004' 4 'Game' (Get-Ts 12 24 11) $null 0 120),
    (New-UpHistRow 101 'AlphaUP' 'BV1abc000005' 5 'Game' (Get-Ts 12 24 12) 0.6 72 120),
    (New-UpHistRow 101 'AlphaUP' 'BV1ABC000005' 5 'Game' (Get-Ts 12 24 13) 0.6 72 120),
    (New-UpHistRow 999 'OtherUP' 'BV1OTHER0001' 9 'Game' (Get-Ts 12 24 14) 0.9 108 120)
)
$upNov = @(
    (New-UpHistRow 101 'AlphaUP' 'BV1ALPHA0006' 6 'Game' (Get-Ts 11 20 10) 0.4 48 120)
)
Write-JsonlFile (Join-Path $upHist '2026-12.jsonl') $upDec
Write-JsonlFile (Join-Path $upHist '2026-11.jsonl') $upNov
Write-JsonlFile (Join-Path $upHist 'watchlater.jsonl') @([ordered]@{ bvid = 'BV1DECOY0001'; title = 'decoy'; added_at = 1766000000 })

$favRowsUp = @(
    (New-UpFavRow 101 'AlphaUP' 'BV1ALPHA0001' 1 'FolderA' @('FolderA', 'FolderB') (Get-Ts 12 20 0) $false),
    (New-UpFavRow 101 'AlphaUP' 'BV1ALPHA0002' 2 'FolderB' @('FolderB') (Get-Ts 12 21 0) $true),
    (New-UpFavRow 101 'AlphaUP' 'BV1FAV000003' 3 'FolderC' $null 0 $false),
    (New-UpFavRow 999 'OtherUP' 'BV1OTHER0001' 9 'FolderA' @('FolderA') (Get-Ts 12 22 0) $false)
)
Write-JsonlFile (Join-Path $upFav 'fav.jsonl') $favRowsUp

$dynRowsUp = @(
    [ordered]@{ id = 'd1'; type = 'DYNAMIC_TYPE_AV'; mid = '101'; uname = 'AlphaUP'; pub_time = '2026-12-20 10:00:00'; ts = (Get-Ts 12 20 10); major_type = 'MAJOR_TYPE_ARCHIVE'; additional_type = ''; title = 'Alpha dynamic one'; url = 'https://t.bilibili.com/d1' },
    [ordered]@{ id = 'd2'; type = 'DYNAMIC_TYPE_AV'; mid = '101'; uname = 'AlphaUP'; pub_time = '2026-12-21 10:00:00'; ts = (Get-Ts 12 21 10); major_type = 'MAJOR_TYPE_ARCHIVE'; additional_type = ''; title = 'Alpha dynamic two'; url = 'https://t.bilibili.com/d2' },
    [ordered]@{ id = 'd3'; type = 'DYNAMIC_TYPE_AV'; mid = '999'; uname = 'OtherUP'; pub_time = '2026-12-21 12:00:00'; ts = (Get-Ts 12 21 12); major_type = 'MAJOR_TYPE_ARCHIVE'; additional_type = ''; title = 'Other dynamic'; url = 'https://t.bilibili.com/d3' }
)
Write-JsonlFile (Join-Path $upDyn '2026-12-21.jsonl') $dynRowsUp

$upPostRows = @(
    [ordered]@{ time = (Get-Ts 12 24 6); mid = '8272905'; up = 'TrackedUP'; bvid = 'BV1POST0001'; title = 'Tracked post one'; created = (Get-Ts 12 23 10); play = 1234; filtered = 0; url = 'https://www.bilibili.com/video/BV1POST0001' },
    [ordered]@{ time = (Get-Ts 12 24 7); mid = '8272905'; up = 'TrackedUP'; bvid = 'BV1POST0002'; title = 'Tracked post two'; created = (Get-Ts 12 24 9); play = 99; filtered = 0; url = 'https://www.bilibili.com/video/BV1POST0002' }
)
Write-JsonlFile (Join-Path $upPosts 'updates.jsonl') $upPostRows

$artManifest = [ordered]@{
    schema = 1; generated = '2026-10-27 19:58:51'; up = [ordered]@{ mid = 101; name = 'AlphaUP' }; mode = 'update'; keywords = @()
    listed = 3; total = 3; saved = 2; filtered = 0; failed = 1
    articles = @(
        [ordered]@{ id = '111'; title = 'Article one'; file = 'articles/cv111.md'; bytes = 100; sha256 = 'x1'; publish_time = (Get-Ts 12 1 12); words = 500 },
        [ordered]@{ id = '222'; title = 'Article two'; file = 'articles/cv222.md'; bytes = 200; sha256 = 'x2'; publish_time = (Get-Ts 12 10 12); words = 800 }
    )
}
[System.IO.File]::WriteAllText((Join-Path $upExport 'manifest.json'), ($artManifest | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

Describe 'preset.ps1 up-profile' {
    It 'resolves a numeric mid and reconciles the local footprint' {
        & $preset -Preset up-profile -Up '101' @upCommon -OutFile $upOut | Out-Null
        Test-Path -LiteralPath $upOut | Should Be $true
        $o = [System.IO.File]::ReadAllText($upOut, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $o.schema | Should Be 'bili-preset/0.1'
        $o.preset | Should Be 'up-profile'
        $o.generatedAt | Should Be $upNow
        $o.window | Should Be $null
        $o.query.resolvedBy | Should Be 'mid'
        $o.query.mid | Should Be '101'
        [int]$o.denominator.rawRows | Should Be 9
        [int]$o.denominator.afterDedup | Should Be 7
        [int]$o.denominator.keyFallbackRows | Should Be 0
        $o.denominator.unit | Should Be 'video-key'
        $o.dataAsOf.history | Should Be '2026-12-24T14:00:00+08:00'
        $o.dataAsOf.fav | Should Be '2026-12-20T00:00:00+08:00'
        $o.dataAsOf.dynamics | Should Be '2026-12-21T12:00:00+08:00'
        $o.dataAsOf.posts | Should Be '2026-12-24T07:00:00+08:00'
        $s = $o.summary
        [int]$s.mid | Should Be 101
        $s.name | Should Be 'AlphaUP'
        $s.followed | Should Be $true
        $s.isSpecial | Should Be $true
        [int]$s.watchRows | Should Be 9
        [int]$s.watchVideos | Should Be 7
        [double]$s.avgCompletion | Should Be 0.55
        [int]$s.favRows | Should Be 3
        [int]$s.favVideos | Should Be 3
        $s.dynamicsObserved | Should Be $true
        [int]$s.dynamicsCount | Should Be 2
        $s.postsTracked | Should Be $false
        $s.postsCount | Should Be $null
        [int]$s.articlesSaved | Should Be 2
        $it = $o.items[0]
        @($it.groups).Count | Should Be 2
        [int]$it.groups[0].tagid | Should Be -10
        $it.groups[0].tag | Should Be 'Special'
        $it.follow.followTime | Should Be '2026-11-01T12:00:00+08:00'
        [int]$it.follow.daysSinceFollow | Should Be 53
        $w = $it.watch
        [int]$w.rows | Should Be 9
        [int]$w.videos | Should Be 7
        $w.firstViewAt | Should Be '2026-11-20T10:00:00+08:00'
        $w.lastViewAt | Should Be '2026-12-24T13:00:00+08:00'
        [double]$w.avgCompletion | Should Be 0.55
        [int]$w.completionRows | Should Be 8
        [int]$w.derivedCompletionRows | Should Be 1
        [int]$w.completionMissingRows | Should Be 1
        [int]$w.partitionsTotal | Should Be 3
        [int]$w.multiTagVideos | Should Be 1
        [int]$w.untaggedVideos | Should Be 1
        @($w.partitions).Count | Should Be 3
        $w.partitions[0].tag | Should Be 'Game'
        [int]$w.partitions[0].videos | Should Be 6
        [double]$w.partitions[0].share | Should Be 0.8571
        ([string]($w.partitions | ForEach-Object { $_.tag })) | Should Match 'Tech'
        ([string]($w.partitions | ForEach-Object { $_.tag })) | Should Match '<empty>'
        $f = $it.favorites
        [int]$f.rows | Should Be 3
        [int]$f.videos | Should Be 3
        [int]$f.invalid | Should Be 1
        $f.lastFavAt | Should Be '2026-12-21T00:00:00+08:00'
        [int]$f.daysSinceLastFav | Should Be 4
        [int]$f.foldersTotal | Should Be 3
        $d = $it.dynamics
        $d.observed | Should Be $true
        [int]$d.count | Should Be 2
        $d.lastDynamicAt | Should Be '2026-12-21T10:00:00+08:00'
        $d.lastDynamicTitle | Should Be 'Alpha dynamic two'
        [int]$d.daysSinceLastDynamic | Should Be 3
        @($d.latest).Count | Should Be 2
        $d.latest[0].id | Should Be 'd2'
        $d.latest[1].id | Should Be 'd1'
        $it.posts.tracked | Should Be $false
        $it.posts.count | Should Be $null
        @($it.posts.latest).Count | Should Be 0
        $it.articles.archived | Should Be $true
        $it.articles.upName | Should Be 'AlphaUP'
        $it.articles.generatedAt | Should Be '2026-10-27 19:58:51'
        [int]$it.articles.saved | Should Be 2
        [int]$it.articles.failed | Should Be 1
        [int]$it.articles.listed | Should Be 3
        @($it.articles.latest).Count | Should Be 2
        $it.articles.latest[0].cvId | Should Be '222'
        $it.articles.latest[1].cvId | Should Be '111'
        (@($o.missing | ForEach-Object { $_.field }) -join ',') | Should Be 'posts'
        (@($o.warnings) -join ' | ') | Should Match 'Tag shares overlap'
        (@($o.provenance) -join ' | ') | Should Match 'follows\\members.jsonl'
        (@($o.provenance) -join ' | ') | Should Match 'export\\articles\\alpha\\manifest.json'
        (@($o.provenance) -join ' | ') | Should Not Match 'watchlater'
    }

    It 'respects -Top for partitions and -Examples for latest lists' {
        $outTop = Join-Path $upRoot 'up-top.json'
        & $preset -Preset up-profile -Up '101' -Top 2 -Examples 1 @upCommon -OutFile $outTop | Out-Null
        $o2 = [System.IO.File]::ReadAllText($outTop, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        @($o2.items[0].watch.partitions).Count | Should Be 2
        [int]$o2.items[0].watch.partitionsTotal | Should Be 3
        $o2.items[0].watch.partitions[0].tag | Should Be 'Game'
        @($o2.items[0].dynamics.latest).Count | Should Be 1
        @($o2.items[0].articles.latest).Count | Should Be 1
    }

    It 'profiles a WatchUps-tracked uploader: posts tracked, other gaps null + reason' {
        $outT = Join-Path $upRoot 'up-tracked.json'
        & $preset -Preset up-profile -Up '8272905' @upCommon -OutFile $outT | Out-Null
        $o = [System.IO.File]::ReadAllText($outT, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $s = $o.summary
        [int]$s.mid | Should Be 8272905
        $s.name | Should Be 'TrackedUP'
        $s.followed | Should Be $false
        $s.isSpecial | Should Be $false
        @($s.groups).Count | Should Be 0
        [int]$s.watchRows | Should Be 0
        [int]$s.watchVideos | Should Be 0
        $s.avgCompletion | Should Be $null
        [int]$s.favRows | Should Be 0
        [int]$s.favVideos | Should Be 0
        $s.dynamicsObserved | Should Be $false
        $s.dynamicsCount | Should Be $null
        $s.postsTracked | Should Be $true
        [int]$s.postsCount | Should Be 2
        $s.articlesSaved | Should Be $null
        $it = $o.items[0]
        $it.follow | Should Be $null
        @($it.watch.partitions).Count | Should Be 0
        [int]$it.watch.partitionsTotal | Should Be 0
        [int]$it.favorites.rows | Should Be 0
        $it.favorites.lastFavAt | Should Be $null
        $it.dynamics.observed | Should Be $false
        $it.dynamics.count | Should Be $null
        $it.dynamics.reason | Should Match 'unobserved'
        $it.posts.tracked | Should Be $true
        $it.posts.lastPostAt | Should Be '2026-12-24T09:00:00+08:00'
        @($it.posts.latest).Count | Should Be 2
        $it.posts.latest[0].bvid | Should Be 'BV1POST0002'
        $it.posts.latest[1].bvid | Should Be 'BV1POST0001'
        [int]$it.posts.latest[0].play | Should Be 99
        $it.articles.archived | Should Be $false
        $it.articles.saved | Should Be $null
        $fields = @($o.missing | ForEach-Object { $_.field })
        ($fields -contains 'follow') | Should Be $true
        ($fields -contains 'watch.avgCompletion') | Should Be $true
        ($fields -contains 'dynamics') | Should Be $true
        ($fields -contains 'articles') | Should Be $true
        ($fields -contains 'posts') | Should Be $false
    }

    It 'resolves UP by unique partial name and by BV (watch or favorites owner)' {
        $outN = Join-Path $upRoot 'up-name.json'
        & $preset -Preset up-profile -Up 'Beta' @upCommon -OutFile $outN | Out-Null
        $o = [System.IO.File]::ReadAllText($outN, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $o.query.resolvedBy | Should Be 'name'
        $o.query.mid | Should Be '202'
        $o.summary.name | Should Be 'BetaUP'
        $o.summary.followed | Should Be $true
        $o.summary.isSpecial | Should Be $false
        $o.items[0].follow.followTime | Should Be $null
        $o.items[0].follow.daysSinceFollow | Should Be $null
        (@($o.missing | ForEach-Object { $_.field }) -join ',') | Should Match 'follow\.followTime'

        & $preset -Preset up-profile -Up 'BV1ALPHA0002' @upCommon -OutFile $outN | Out-Null
        $ob = [System.IO.File]::ReadAllText($outN, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $ob.query.resolvedBy | Should Be 'bvid'
        $ob.query.bvid | Should Be 'BV1ALPHA0002'
        $ob.query.bvidOwnerSource | Should Be 'watch'
        $ob.query.mid | Should Be '101'
        [int]$ob.summary.mid | Should Be 101

        & $preset -Preset up-profile -Up 'bv1fav000003' @upCommon -OutFile $outN | Out-Null
        $of = [System.IO.File]::ReadAllText($outN, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $of.query.resolvedBy | Should Be 'bvid'
        $of.query.bvidOwnerSource | Should Be 'favorites'
        $of.query.mid | Should Be '101'
    }

    It 'emits null + reason (not invented zeros) for a mid with no local rows' {
        $outU = Join-Path $upRoot 'up-unknown.json'
        & $preset -Preset up-profile -Up '424242' @upCommon -OutFile $outU | Out-Null
        $o = [System.IO.File]::ReadAllText($outU, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $s = $o.summary
        $s.name | Should Be '424242'
        $s.followed | Should Be $false
        [int]$s.watchRows | Should Be 0
        [int]$s.watchVideos | Should Be 0
        $s.avgCompletion | Should Be $null
        [int]$s.favRows | Should Be 0
        $s.dynamicsObserved | Should Be $false
        $s.dynamicsCount | Should Be $null
        $s.postsTracked | Should Be $false
        $s.postsCount | Should Be $null
        $s.articlesSaved | Should Be $null
        $it = $o.items[0]
        $it.follow | Should Be $null
        @($it.watch.partitions).Count | Should Be 0
        [int]$it.watch.partitionsTotal | Should Be 0
        $it.favorites.lastFavAt | Should Be $null
        $it.dynamics.count | Should Be $null
        $it.dynamics.reason | Should Match 'unobserved'
        $it.posts.count | Should Be $null
        $it.articles.archived | Should Be $false
        $fields = @($o.missing | ForEach-Object { $_.field })
        @($fields | Where-Object { $_ -eq 'follow' }).Count | Should Be 1
        ($fields -contains 'watch.avgCompletion') | Should Be $true
        ($fields -contains 'dynamics') | Should Be $true
        ($fields -contains 'posts') | Should Be $true
        ($fields -contains 'articles') | Should Be $true
        (@($o.missing | Where-Object { $_.field -eq 'watch.avgCompletion' })[0].reason) | Should Match 'no computable completion'
    }

    It 'prints a readable -Table line for up-profile' {
        $txt = & $preset -Preset up-profile -Up '101' @upCommon -Table
        $joined = (@($txt) -join "`n")
        $joined | Should Match '\[up-profile\] mid=101 name=AlphaUP followed=True special=True'
        $joined | Should Match 'watch: rows=9 videos=7'
        $joined | Should Match 'partitions\(3\): Game:6'
        $joined | Should Match 'posts: tracked=False'
        $joined | Should Match 'articles: archived=True saved=2 failed=1'
        $joined | Should Match 'missing: posts'
    }

    It 'refuses an -OutFile inside DataRoot and fails loudly on ambiguous or missing -Up' {
        $badInside = Join-Path $upData 'up-out.json'
        $base = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $preset, '-Preset', 'up-profile', '-DataRoot', $upData, '-FavDir', 'fav', '-HistoryDir', 'hist', '-MasterFile', 'fav.jsonl', '-FollowDir', 'follows', '-DynamicDir', 'dynamics', '-WatchUpDir', 'upupdates', '-ExportDir', 'export', '-Now', $upNow)
        & powershell.exe @($base + @('-Up', '101', '-OutFile', $badInside)) | Out-Null
        $LASTEXITCODE | Should Be 2
        Test-Path -LiteralPath $badInside | Should Be $false

        # These calls are expected to fail and print an error; keep their stderr
        # from becoming a terminating error under the runner's Stop preference.
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & powershell.exe @($base + @('-Up', 'AlphaUP')) 2>$null | Out-Null
            $LASTEXITCODE | Should Not Be 0
            & powershell.exe @($base + @('-Up', 'NoSuchUP')) 2>$null | Out-Null
            $LASTEXITCODE | Should Not Be 0
            & powershell.exe @($base + @('-Up', 'BV1NOSUCH001')) 2>$null | Out-Null
            $LASTEXITCODE | Should Not Be 0
            & powershell.exe @($base) 2>$null | Out-Null
            $LASTEXITCODE | Should Not Be 0
        } finally { $ErrorActionPreference = $prevEap }
    }
}

# ============================================================================
#  up-profile edge cases (review fixes 2026-12-25)
# ============================================================================
Describe 'preset.ps1 up-profile edge cases' {
    $eRoot = Join-Path $tmp 'upedge'
    $eData = Join-Path $eRoot 'data'
    $eFollow = Join-Path $eData 'follows'
    $eHist = Join-Path $eData 'hist'
    $eFav = Join-Path $eData 'fav'
    $eDyn = Join-Path $eData 'dynamics'
    $ePosts = Join-Path $eData 'upupdates'
    $eArtA = Join-Path $eData 'export\articles\epsilon-a'
    $eArtB = Join-Path $eData 'export\articles\epsilon-b'
    foreach ($d in @($eFollow, $eHist, $eFav, $eDyn, $ePosts, $eArtA, $eArtB)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    $eNow = '2026-12-25T00:00:00+08:00'
    $eCfg = Join-Path $eRoot 'config.json'
    [System.IO.File]::WriteAllText($eCfg, '{"WatchUps":[{"mid":"8272905","name":"TrackedUP","enabled":true}]}', (New-Object System.Text.UTF8Encoding($false)))
    $eCommon = @{ DataRoot = $eData; FavDir = 'fav'; HistoryDir = 'hist'; MasterFile = 'fav.jsonl'; FollowDir = 'follows'; DynamicDir = 'dynamics'; WatchUpDir = 'upupdates'; ExportDir = 'export'; ConfigFile = $eCfg; Now = $eNow }
    $specialTag = -join @([char]0x7279, [char]0x522B, [char]0x5173, [char]0x6CE8)
    $eFt = Get-Ts 11 1 12

    Write-JsonlFile (Join-Path $eFollow 'members.jsonl') @(
        [ordered]@{ tagid = -10; tag = 'Special'; mid = 101; uname = 'AlphaUP'; follow_time = $eFt },
        [ordered]@{ tagid = 5; tag = 'Other'; mid = 102; uname = 'xBV1ALPHA0002y'; follow_time = '' },
        [ordered]@{ tagid = 7; tag = $specialTag; mid = 103; uname = 'GammaUP'; follow_time = $eFt },
        [ordered]@{ tagid = 5; tag = 'Other'; mid = 104; uname = 'DeltaUP'; follow_time = 0 },
        [ordered]@{ tagid = 5; tag = 'Other'; mid = 104; uname = 'DeltaUP'; follow_time = $eFt }
    )
    Write-JsonlFile (Join-Path $eHist '2026-12.jsonl') @(
        (New-UpHistRow 101 'AlphaUP' 'BV1ALPHA0002' 2 'Game' (Get-Ts 12 20 10) 0.5 60 120),
        (New-UpHistRow 105 'EpsilonUP' 'BV1EPSILON01' 7 'Game' (Get-Ts 12 20 11) 0.5 60 120)
    )
    Write-JsonlFile (Join-Path $eFav 'fav.jsonl') @(
        (New-UpFavRow 101 'AlphaUP' 'BV1ALPHA0002' 2 'FolderA' @('FolderA') (Get-Ts 12 20 0) $true),
        (New-UpFavRow 101 'AlphaUP' 'BV1ALPHA0002' 2 'FolderA' @('FolderA') (Get-Ts 12 21 0) $true),
        (New-UpFavRow 105 'EpsilonUP' 'BV1EPSILON01' 7 'FolderA' @('FolderA') (Get-Ts 12 20 0) $false)
    )
    Write-JsonlFile (Join-Path $eDyn '2026-12-21.jsonl') @(
        [ordered]@{ id = 'dx'; type = 'DYNAMIC_TYPE_AV'; mid = '101'; uname = 'AlphaUP'; pub_time = ''; ts = [long]999999999999999999; major_type = 'MAJOR_TYPE_ARCHIVE'; additional_type = ''; title = 'bad ts'; url = 'https://t.bilibili.com/dx' },
        [ordered]@{ id = 'dok'; type = 'DYNAMIC_TYPE_AV'; mid = '101'; uname = 'AlphaUP'; pub_time = '2026-12-21 10:00:00'; ts = (Get-Ts 12 21 10); major_type = 'MAJOR_TYPE_ARCHIVE'; additional_type = ''; title = 'good'; url = 'https://t.bilibili.com/dok' }
    )
    Write-JsonlFile (Join-Path $ePosts 'updates.jsonl') @(
        [ordered]@{ time = [long]999999999999999999; mid = '8272905'; up = 'TrackedUP'; bvid = 'BV1POST0001'; title = 'bad time'; created = [long]999999999999999999; play = 1; filtered = 0; url = '' },
        [ordered]@{ time = (Get-Ts 12 24 8); mid = '8272905'; up = 'TrackedUP'; bvid = 'BV1POST0003'; title = 'boundary 2100'; created = [long]4102444801; play = 3; filtered = 0; url = '' },
        [ordered]@{ time = (Get-Ts 12 24 6); mid = '8272905'; up = 'TrackedUP'; bvid = 'BV1POST0002'; title = 'good'; created = (Get-Ts 12 24 9); play = 9; filtered = 0; url = '' }
    )
    $eManA = [ordered]@{ schema = 1; generated = '2026-12-25T01:00:00+08:00'; up = [ordered]@{ mid = 105; name = 'EpsilonUP' }; listed = 1; total = 1; saved = 10; filtered = 0; failed = 0; articles = @([ordered]@{ id = '101'; title = 'A1'; file = 'a.md'; bytes = 1; sha256 = 'x'; publish_time = (Get-Ts 12 1 12); words = 1 }) }
    $eManB = [ordered]@{ schema = 1; generated = '2026-12-25 02:00:00'; up = [ordered]@{ mid = 105; name = 'EpsilonUP' }; listed = 1; total = 1; saved = 20; filtered = 0; failed = 0; articles = @([ordered]@{ id = '201'; title = 'B1'; file = 'b.md'; bytes = 1; sha256 = 'x'; publish_time = (Get-Ts 12 2 12); words = 1 }) }
    [System.IO.File]::WriteAllText((Join-Path $eArtA 'manifest.json'), ($eManA | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    [System.IO.File]::WriteAllText((Join-Path $eArtB 'manifest.json'), ($eManB | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))

    It 'anchors the BV pattern so a UP name containing a BV substring resolves by name' {
        $out1 = Join-Path $eRoot 'out-102.json'
        & $preset -Preset up-profile -Up 'xBV1ALPHA0002y' @eCommon -OutFile $out1 | Out-Null
        $o = [System.IO.File]::ReadAllText($out1, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $o.query.resolvedBy | Should Be 'name'
        $o.query.mid | Should Be '102'
        $o.query.bvid | Should Be $null
        $o.items[0].name | Should Be 'xBV1ALPHA0002y'
    }

    It 'treats tagid -10 and the special tag name as the same special flag' {
        $out3 = Join-Path $eRoot 'out-103.json'
        & $preset -Preset up-profile -Up '103' @eCommon -OutFile $out3 | Out-Null
        $o = [System.IO.File]::ReadAllText($out3, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $o.summary.followed | Should Be $true
        $o.summary.isSpecial | Should Be $true
        $o.items[0].isSpecial | Should Be $true
        [int]@($o.items[0].groups)[0].tagid | Should Be 7
    }

    It 'ignores zero or negative follow_time and keeps the earliest positive one' {
        $out4 = Join-Path $eRoot 'out-104.json'
        & $preset -Preset up-profile -Up '104' @eCommon -OutFile $out4 | Out-Null
        $o = [System.IO.File]::ReadAllText($out4, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $o.items[0].follow.followTime | Should Be '2026-11-01T12:00:00+08:00'
        (@($o.missing | Where-Object { $_.field -eq 'follow.followTime' })).Count | Should Be 0
    }

    It 'drops extreme timestamps without crashing and reports duplicate favorite rows honestly' {
        $out101 = Join-Path $eRoot 'out-101b.json'
        & $preset -Preset up-profile -Up '101' @eCommon -OutFile $out101 | Out-Null
        $o = [System.IO.File]::ReadAllText($out101, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        [int]$o.summary.watchRows | Should Be 1
        [int]$o.summary.dynamicsCount | Should Be 1
        [int]$o.items[0].favorites.rows | Should Be 2
        [int]$o.items[0].favorites.videos | Should Be 1
        [int]$o.items[0].favorites.invalid | Should Be 2
        (@($o.warnings) -join ' | ') | Should Match 'rows exceed distinct videos'
        # the undatable dynamics row is skipped and counted as malformed/skipped
        (@($o.warnings) -join ' | ') | Should Match 'malformed/skipped json lines: 1'

        $outP = Join-Path $eRoot 'out-8272905.json'
        & $preset -Preset up-profile -Up '8272905' @eCommon -OutFile $outP | Out-Null
        $op = [System.IO.File]::ReadAllText($outP, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $op.summary.postsTracked | Should Be $true
        # rows are all kept (count=3); extreme and out-of-range created times are not used
        [int]$op.summary.postsCount | Should Be 3
        $op.items[0].posts.lastPostAt | Should Be '2026-12-24T09:00:00+08:00'
        @($op.items[0].posts.latest)[0].bvid | Should Be 'BV1POST0002'
    }

    It 'picks the newest article manifest by parsed time, not by raw string order' {
        $out5 = Join-Path $eRoot 'out-105.json'
        & $preset -Preset up-profile -Up '105' @eCommon -OutFile $out5 | Out-Null
        $o = [System.IO.File]::ReadAllText($out5, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        [int]$o.summary.articlesSaved | Should Be 20
        $o.items[0].articles.generatedAt | Should Be '2026-12-25 02:00:00'
        @($o.items[0].articles.latest)[0].cvId | Should Be '201'
    }

    It 'returns null plus reason for missing members.jsonl and missing updates.jsonl' {
        $nData = Join-Path $eRoot 'nodata'
        $nFav = Join-Path $nData 'fav'
        $nHist = Join-Path $nData 'hist'
        New-Item -ItemType Directory -Path $nFav -Force | Out-Null
        New-Item -ItemType Directory -Path $nHist -Force | Out-Null
        Write-JsonlFile (Join-Path $nFav 'fav.jsonl') @()
        $nCommon = @{ DataRoot = $nData; FavDir = 'fav'; HistoryDir = 'hist'; MasterFile = 'fav.jsonl'; FollowDir = 'follows'; DynamicDir = 'dynamics'; WatchUpDir = 'upupdates'; ExportDir = 'export'; ConfigFile = $eCfg; Now = $eNow }
        $outN = Join-Path $eRoot 'out-nodata.json'
        & $preset -Preset up-profile -Up '8272905' @nCommon -OutFile $outN | Out-Null
        $o = [System.IO.File]::ReadAllText($outN, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $o.summary.followed | Should Be $null
        $o.summary.isSpecial | Should Be $null
        $o.summary.groups | Should Be $null
        $o.items[0].follow | Should Be $null
        $o.items[0].isSpecial | Should Be $null
        $o.items[0].groups | Should Be $null
        (@($o.missing | Where-Object { $_.field -eq 'follows' })).Count | Should Be 1
        (@($o.missing | Where-Object { $_.field -eq 'follow' })).Count | Should Be 0
        $o.summary.postsTracked | Should Be $true
        $o.summary.postsCount | Should Be $null
        $o.items[0].posts.count | Should Be $null
        $o.items[0].posts.reason | Should Match 'updates\.jsonl is missing'
        (@($o.missing | Where-Object { $_.field -eq 'posts' })).Count | Should Be 1
    }

    It 'resolves a relative -ConfigFile against the current location' {
        $outR = Join-Path $eRoot 'out-relcfg.json'
        Push-Location $eRoot
        try {
            & $preset -Preset up-profile -Up '8272905' -DataRoot $eData -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -FollowDir 'follows' -DynamicDir 'dynamics' -WatchUpDir 'upupdates' -ExportDir 'export' -ConfigFile 'config.json' -Now $eNow -OutFile $outR | Out-Null
        }
        finally { Pop-Location }
        $o = [System.IO.File]::ReadAllText($outR, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $o.summary.postsTracked | Should Be $true
        (@($o.warnings) -join ' | ') | Should Not Match 'config.WatchUps is unavailable'
    }
}

Describe 'preset.ps1 delayed-revisit' {
    $rvRoot = Join-Path $tmp 'rv-preset'
    $rvData = Join-Path $rvRoot 'data'
    $rvDir = Join-Path $rvData 'revisit'
    New-Item -ItemType Directory -Path $rvDir -Force | Out-Null
    $rvNow = '2026-12-26T00:00:00+08:00'
    $rvBase = [ordered]@{ ok = $true; at = '2026-12-20T00:00:00+08:00'; snapshotId = 's-base'; file = 'BV1X\s-base.json'; commentCount = 10; endReached = $true; error = $null }
    $rvDiff = [ordered]@{
        baselineAt = '2026-12-20T00:00:00+08:00'; currentAt = '2026-12-25T12:30:00+08:00'
        baselineCount = 10; currentCount = 13; newCount = 3; missingFromWindowCount = 0
        topNewComments = @([ordered]@{ rpid = 'r9'; uname = 'u9'; ctime = 100; msg = 'hello new'; like = 12; rcount = 0 })
        keywords = [ordered]@{ added = @([ordered]@{ term = 'ai'; count = 4 }); removed = @([ordered]@{ term = 'old'; count = 2 }); movers = @([ordered]@{ term = 'gun'; before = 2; after = 5; delta = 3 }) }
        statsDelta = @([ordered]@{ field = 'view'; before = 100; after = 160; delta = 60 }, [ordered]@{ field = 'danmaku'; before = 5; after = 9; delta = 4 }, [ordered]@{ field = 'fav'; before = 20; after = 20; delta = 0 })
        partialWindow = $false; note = 'sample note'
    }
    $rvEntries = @(
        [ordered]@{ id = 'e0'; bvid = 'BV1DUE0'; aid = '1'; title = 'due first'; note = ''; markedAt = '2026-12-18T06:00:00+08:00'; dueAt = '2026-12-25T06:00:00+08:00'; delaySeconds = 604800; delayDays = 7; status = 'pending'; attempts = 0; lastAttemptAt = $null; lastError = $null; baseline = $rvBase; latest = $null },
        [ordered]@{ id = 'e1'; bvid = 'BV1FUTURE'; aid = '2'; title = 'future'; note = ''; markedAt = '2026-12-25T00:00:00+08:00'; dueAt = '2027-01-01T00:00:00+08:00'; delaySeconds = 604800; delayDays = 7; status = 'pending'; attempts = 0; lastAttemptAt = $null; lastError = $null; baseline = $rvBase; latest = $null },
        [ordered]@{ id = 'e2'; bvid = 'BV1DUE'; aid = '3'; title = 'due second'; note = 'n2'; markedAt = '2026-12-18T12:00:00+08:00'; dueAt = '2026-12-25T12:00:00+08:00'; delaySeconds = 604800; delayDays = 7; status = 'pending'; attempts = 0; lastAttemptAt = $null; lastError = $null; baseline = $rvBase; latest = $null },
        [ordered]@{ id = 'e3'; bvid = 'BV1DONE'; aid = '4'; title = 'done with diff'; note = ''; markedAt = '2026-12-20T00:00:00+08:00'; dueAt = '2026-12-24T00:00:00+08:00'; delaySeconds = 345600; delayDays = 4; status = 'done'; attempts = 1; lastAttemptAt = '2026-12-25T12:30:00+08:00'; lastError = $null; baseline = $rvBase; latest = [ordered]@{ ok = $true; at = '2026-12-25T12:30:00+08:00'; snapshotId = 's-latest'; file = 'BV1DONE\s-latest.json'; commentCount = 13; endReached = $true; diff = $rvDiff; diffError = $null } },
        [ordered]@{ id = 'e4'; bvid = 'BV1FAIL'; aid = '5'; title = 'failed one'; note = ''; markedAt = '2026-12-18T00:00:00+08:00'; dueAt = '2026-12-25T00:00:00+08:00'; delaySeconds = 60; delayDays = 0; status = 'failed'; attempts = 1; lastAttemptAt = '2026-12-25T00:00:01+08:00'; lastError = 'baseline snapshot unavailable'; baseline = [ordered]@{ ok = $false; at = '2026-12-18T00:00:00+08:00'; snapshotId = $null; file = $null; commentCount = $null; endReached = $null; error = 'nav/wbi_img failed' }; latest = $null },
        [ordered]@{ id = 'e6'; bvid = 'BV1DONE2'; aid = '6'; title = 'done no diff'; note = ''; markedAt = '2026-12-24T12:00:00+08:00'; dueAt = '2026-12-24T12:00:00+08:00'; delaySeconds = 0; delayDays = 0; status = 'done'; attempts = 1; lastAttemptAt = '2026-12-24T12:00:01+08:00'; lastError = $null; baseline = $rvBase; latest = $null }
    )
    $rvQueue = [ordered]@{ schema = 'bili-revisit-queue/0.1'; updatedAt = '2026-12-25T12:30:05+08:00'; entries = $rvEntries }
    [System.IO.File]::WriteAllText((Join-Path $rvDir 'queue.json'), ($rvQueue | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))

    $rvRaw = (@(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset delayed-revisit -DataRoot $rvData -RevisitDir 'revisit' -Now $rvNow) -join "`n")
    $rvEnv = $rvRaw | ConvertFrom-Json

    It 'summarises pending, due, scheduled, done, failed and ready reports' {
        $s = $rvEnv.summary
        $rvEnv.preset | Should Be 'delayed-revisit'
        $rvEnv.schema | Should Be 'bili-preset/0.1'
        $rvEnv.generatedAt | Should Be $rvNow
        $s.total | Should Be 6
        $s.pending | Should Be 3
        $s.due | Should Be 2
        $s.scheduled | Should Be 1
        $s.done | Should Be 2
        $s.failed | Should Be 1
        $s.otherStatus | Should Be 0
        $s.reportsReady | Should Be 1
        $s.reportsWithNewComments | Should Be 1
        $s.partialWindowReports | Should Be 0
        (@($s.dueBvids) -join ',') | Should Be 'BV1DUE0,BV1DUE'
        $rvEnv.dataAsOf.queueUpdatedAt | Should Be '2026-12-25T12:30:05+08:00'
        $rvEnv.dataAsOf.latestSnapshotAt | Should Be '2026-12-25T12:30:00+08:00'
        $rvEnv.denominator.entries | Should Be 6
        $s.rule | Should Match 'a failed snapshot fetch or save leaves the entry pending with lastError'
        $s.rule | Should Not Match 'failed = baseline missing/unreadable or snapshot fetch failed'
        @($rvEnv.missing).Count | Should Be 0
    }

    It 'orders due first then scheduled, failed and done; carries actions and diff fields' {
        (@($rvEnv.items | ForEach-Object { $_.id }) -join ',') | Should Be 'e0,e2,e1,e4,e3,e6'
        (@($rvEnv.items | ForEach-Object { @($_.suggestedActions) -join '+' }) -join ',') | Should Be 'run-revisit,run-revisit,wait-until-due,inspect-error,read-report,no-diff-recorded'
        $rvEnv.items[0].daysUntilDue | Should Be 0
        $rvEnv.items[2].daysUntilDue | Should Be 6
        $rvEnv.items[4].daysUntilDue | Should Be -2
        $rvEnv.items[0].reportReady | Should Be $false
        $rvEnv.items[4].reportReady | Should Be $true
        $rvEnv.items[5].reportReady | Should Be $false
        $rvEnv.items[4].latest.newCount | Should Be 3
        $rvEnv.items[4].latest.baselineCount | Should Be 10
        $rvEnv.items[4].latest.partialWindow | Should Be $false
        $rvEnv.items[4].latest.topNewComments[0].like | Should Be 12
        $rvEnv.items[4].latest.keywords.added[0].term | Should Be 'ai'
        $rvEnv.items[4].latest.keywords.removed[0].count | Should Be 2
        $rvEnv.items[4].latest.keywords.movers[0].delta | Should Be 3
        $rvEnv.items[4].latest.statsDelta[0].delta | Should Be 60
        $rvEnv.items[4].latest.statsDelta[2].delta | Should Be 0
        $rvEnv.items[3].lastError | Should Be 'baseline snapshot unavailable'
        $rvEnv.items[0].baseline.ok | Should Be $true
        $rvEnv.items[0].note | Should Be ''
    }

    It 'adds the non-full-site warnings and provenance' {
        $w = (@($rvEnv.warnings) -join ' | ')
        $w | Should Match 'not the full site'
        $w | Should Match 'Short-delay entries'
        $w | Should Match 'read-only'
        @($rvEnv.warnings).Count | Should Be 3
        (@($rvEnv.provenance) -join ',') | Should Be 'revisit\queue.json,revisit\<bvid>\<snapshotId>.json'
    }

    It 'prints a readable table with due header, top new comment and stats delta' {
        $rvTable = (@(& powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset delayed-revisit -DataRoot $rvData -RevisitDir 'revisit' -Now $rvNow -Table) -join "`n")
        $rvTable | Should Match '\[delayed-revisit\] generatedAt=2026-12-26T00:00:00\+08:00 total=6 pending=3 due=2 scheduled=1 done=2 failed=1 reportsReady=1 withNew=1'
        $rvTable | Should Match '#1 BV1DUE0 \[pending\]'
        $rvTable | Should Match '#5 BV1DONE \[done\]'
        $rvTable | Should Match 'new=3 window=10->13 missingFromWindow=0 partialWindow=False'
        $rvTable | Should Match 'top: 12 likes \| u9: hello new'
        $rvTable | Should Match 'kw\+ ai\(4\)'
        $rvTable | Should Match 'stats view:100->160 \(60\)'
    }

    It 'refuses a missing queue, an unsupported schema and OutFile inside the queue' {
        $rvPrev = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $rvEmpty = Join-Path $rvRoot 'empty\data'
            New-Item -ItemType Directory -Path $rvEmpty -Force | Out-Null
            $err1 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset delayed-revisit -DataRoot $rvEmpty -RevisitDir 'revisit' -Now $rvNow 2>&1
            $LASTEXITCODE | Should Not Be 0
            (@($err1) -join ' ') | Should Match 'revisit queue not found'

            $badData = Join-Path $rvRoot 'bad\data'
            New-Item -ItemType Directory -Path (Join-Path $badData 'revisit') -Force | Out-Null
            [System.IO.File]::WriteAllText((Join-Path $badData 'revisit\queue.json'), '{"schema":"bogus","entries":[]}', (New-Object System.Text.UTF8Encoding($false)))
            $err2 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset delayed-revisit -DataRoot $badData -RevisitDir 'revisit' -Now $rvNow 2>&1
            $LASTEXITCODE | Should Not Be 0
            (@($err2) -join ' ') | Should Match 'schema unsupported'

            $qpath = Join-Path $rvDir 'queue.json'
            $hq = (Get-FileHash -LiteralPath $qpath).Hash
            & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset delayed-revisit -DataRoot $rvData -RevisitDir 'revisit' -Now $rvNow -OutFile $qpath | Out-Null
            $LASTEXITCODE | Should Be 2
            (Get-FileHash -LiteralPath $qpath).Hash | Should Be $hq
        } finally { $ErrorActionPreference = $rvPrev }
    }
}

Describe 'preset.ps1 collection-audit' {
    $colRoot = Join-Path $tmp 'col'
    $colData = Join-Path $colRoot 'data'
    $colDir = Join-Path $colData 'collections'
    New-Item -ItemType Directory -Path $colDir -Force | Out-Null
    $colNow = '2026-12-25T00:00:00+08:00'
    $seenAt = '2026-12-25T02:55:00+08:00'
    $oldMid = [long]([DateTimeOffset]::new(2025, 6, 1, 0, 0, 0, [TimeSpan]::FromHours(8))).ToUnixTimeSeconds()
    $oldFolder = [long]([DateTimeOffset]::new(2025, 2, 1, 0, 0, 0, [TimeSpan]::FromHours(8))).ToUnixTimeSeconds()
    $octTime = [long]([DateTimeOffset]::new(2026, 10, 1, 0, 0, 0, [TimeSpan]::FromHours(8))).ToUnixTimeSeconds()

    function New-ColRow {
        param([string]$Id, [int]$Type, [int]$Attr, [int]$State, [long]$Mtime, [int]$Media, [string]$Title, [string]$UpMid, [string]$UpName)
        return [ordered]@{ id = $Id; fid = '0'; mid = $UpMid; type = $Type; attr = $Attr; attr_desc = ''; state = $State; title = $Title; upper_mid = $UpMid; upper_name = $UpName; ctime = 0; mtime = $Mtime; fav_state = 0; media_count = $Media; view_count = 0; vt = 0; is_top = 0; recent_fav = 0; play_switch = 0; cover_type = 0; is_kid_playlist = $false; first_seen_at = $seenAt; last_seen_at = $seenAt }
    }

    $colRowsMain = @(
        (New-ColRow '100' 21 0 0 (Get-Ts 12 20) 3 'Recent Season' '9001' 'UpA'),
        (New-ColRow '200' 21 1 1 0 0 'Dead Season' '' ''),
        (New-ColRow '300' 21 0 0 $oldMid 2 'Old Season' '9002' 'UpB'),
        (New-ColRow '400' 21 0 0 (Get-Ts 12 23) 2 'Refused Season' '9003' 'UpC'),
        (New-ColRow '500' 11 22 0 $oldFolder 365 'Folder Attr22' '9004' 'UpD'),
        (New-ColRow '600' 11 23 1 $octTime 686 'Folder Attr23' '9005' 'UpE')
    )
    Write-JsonlFile (Join-Path $colDir 'collected.jsonl') $colRowsMain
    Write-JsonlFile (Join-Path $colDir '100.jsonl') @(
        [ordered]@{ kind = 'season'; id = '100'; title = 'Recent Season'; media_count = 3; code = 0; message = ''; observed_at = '2026-12-25T02:00:00+08:00'; pages = 1; fetched = 3 },
        [ordered]@{ kind = 'media'; season_id = '100'; index = 0; pubtime = (Get-Ts 12 15) },
        [ordered]@{ kind = 'media'; season_id = '100'; index = 1; pubtime = (Get-Ts 12 18) },
        [ordered]@{ kind = 'media'; season_id = '100'; index = 2; pubtime = (Get-Ts 12 10) }
    )
    Write-JsonlFile (Join-Path $colDir '300.jsonl') @(
        [ordered]@{ kind = 'season'; id = '300'; title = 'Old Season'; media_count = 2; code = 0; message = ''; observed_at = '2026-12-24T20:00:00+08:00'; pages = 1; fetched = 2 },
        [ordered]@{ kind = 'media'; season_id = '300'; index = 0; pubtime = 1746000000 },
        [ordered]@{ kind = 'media'; season_id = '300'; index = 1; pubtime = 1746100000 }
    )
    Write-JsonlFile (Join-Path $colDir '400.jsonl') @(
        [ordered]@{ kind = 'season'; id = '400'; title = 'Refused Season'; media_count = 2; code = -404; message = 'gone'; observed_at = '2026-12-25T01:00:00+08:00'; pages = 0; fetched = 0 }
    )
    Write-JsonlFile (Join-Path $colDir 'runs.jsonl') @(
        [ordered]@{ run_at = '2026-12-24T03:00:00+08:00'; mode = 'collections'; ok = $true; new = 5; dropped = 2 },
        [ordered]@{ run_at = '2026-12-25T02:00:00+08:00'; mode = 'collections'; ok = $true; new = 4; dropped = 3 },
        [ordered]@{ run_at = '2026-12-25T02:30:00+08:00'; mode = 'collection-details'; ok = $true; done = 3 }
    )
    $colOut = & $preset -Preset collection-audit -DataRoot $colData -CollectionDir 'collections' -Now $colNow -StaleDays 180
    $envCol = (@($colOut) -join "`n") | ConvertFrom-Json

    It 'summarises flags, dormancy, detail coverage and last run' {
        $envCol.schema | Should Be 'bili-preset/0.1'
        $envCol.preset | Should Be 'collection-audit'
        $envCol.window | Should Be $null
        $envCol.denominator.unit | Should Be 'collection-id'
        $envCol.denominator.rawRows | Should Be 6
        $envCol.denominator.afterDedup | Should Be 6
        $s = $envCol.summary
        $s.total | Should Be 6
        $s.ugcSeasons | Should Be 4
        $s.folders | Should Be 2
        $s.otherTypes | Should Be 0
        $s.typeCounts.'21' | Should Be 4
        $s.typeCounts.'11' | Should Be 2
        $s.invalid | Should Be 3
        $s.invalidByFlag | Should Be 2
        $s.invalidByDetailRefusal | Should Be 1
        $s.dormant | Should Be 2
        $s.empty | Should Be 1
        $s.staleDays | Should Be 180
        $s.mediaTotal | Should Be 1058
        $s.mediaFetched | Should Be 5
        $s.detailsAvailable | Should Be 2
        $s.detailsMissingAmongUgcSeasons | Should Be 1
        $s.detailsRefused | Should Be 1
        $s.detailCountMismatch | Should Be 0
        $s.listVsDetailCountDiff | Should Be 0
        $s.returned | Should Be 6
        $s.lastRunAt | Should Be '2026-12-25T02:00:00+08:00'
        $s.lastRunOk | Should Be $true
        $s.lastRunNew | Should Be 4
        $s.lastRunDropped | Should Be 3
        $envCol.dataAsOf.collections | Should Be $seenAt
        $envCol.dataAsOf.details | Should Be '2026-12-25T02:00:00+08:00'
    }

    It 'orders candidates first: invalid, dormant, others' {
        $ids = @($envCol.items | ForEach-Object { [string]$_.id })
        ($ids -join ',') | Should Be '600,400,200,500,300,100'
        $envCol.items[0].typeLabel | Should Be 'folder'
        $envCol.items[1].typeLabel | Should Be 'ugcSeason'
        $envCol.items[1].suggestedActions -join ',' | Should Be 'review-invalid'
        $envCol.items[2].suggestedActions -join ',' | Should Be 'review-invalid,fetch-details'
    }

    It 'computes per-item validity, dormancy and detail fields' {
        $by = @{}
        foreach ($it in $envCol.items) { $by[[string]$it.id] = $it }
        $a = $by['100']
        $a.invalid | Should Be $false
        $a.dormant | Should Be $false
        $a.empty | Should Be $false
        $a.daysSinceUpdate | Should Be 5
        $a.updatedAt | Should Be '2026-12-20T00:00:00+08:00'
        $a.createdAt | Should Be $null
        $a.mediaCount | Should Be 3
        $a.mediaFetched | Should Be 3
        $a.mediaComplete | Should Be $true
        $a.details.code | Should Be 0
        $a.details.fetched | Should Be 3
        $a.details.mediaCount | Should Be 3
        $a.details.complete | Should Be $true
        $a.details.lastItemAt | Should Be '2026-12-18T00:00:00+08:00'
        $a.daysSinceLastItem | Should Be 7
        $a.suggestedActions -join ',' | Should Be 'keep'
        $a.upper.name | Should Be 'UpA'

        $b = $by['200']
        $b.invalid | Should Be $true
        $b.updatedAt | Should Be $null
        $b.daysSinceUpdate | Should Be $null
        $b.details | Should Be $null
        $b.mediaFetched | Should Be $null
        $b.mediaComplete | Should Be $null
        ($b.invalidReasons -join ' | ') | Should Match 'bilibili-flag'

        $d = $by['400']
        $d.invalid | Should Be $true
        $d.details.code | Should Be -404
        $d.details.message | Should Be 'gone'
        $d.mediaFetched | Should Be $null
        $d.mediaComplete | Should Be $null
        ($d.invalidReasons -join ' | ') | Should Match 'detail-refusal: code -404'
        $d.suggestedActions -join ',' | Should Be 'review-invalid'

        $f = $by['500']
        $f.typeLabel | Should Be 'folder'
        $f.attr | Should Be 22
        $f.invalid | Should Be $false
        $f.dormant | Should Be $true
        $f.details | Should Be $null
        $f.suggestedActions -join ',' | Should Be 'review-dormant'

        $g = $by['600']
        $g.invalid | Should Be $true
        $g.invalidReasons.Length | Should Be 1
        $g.suggestedActions -join ',' | Should Be 'review-invalid'
    }

    It 'reports missing fields and warnings for the snapshot' {
        $missBy = @{}
        foreach ($m in $envCol.missing) { $missBy[[string]$m.field] = $m }
        $missBy['details'].affected | Should Be 1
        $missBy['details.refused'].affected | Should Be 1
        $missBy['updatedAt'].affected | Should Be 1
        $missBy['createdAt'].affected | Should Be 6
        $w = @($envCol.warnings) -join ' | '
        $w | Should Match 'Read-only audit'
        $w | Should Match 'attr carries other bits'
        (@($envCol.provenance) -join ' | ') | Should Match 'collections\\collected.jsonl'
    }

    It 'honours -StaleDays and is deterministic' {
        $out600 = (@(& $preset -Preset collection-audit -DataRoot $colData -CollectionDir 'collections' -Now $colNow -StaleDays 600) -join "`n") | ConvertFrom-Json
        $out600.summary.dormant | Should Be 1
        $out600.items[3].id | Should Be '500'
        $out600.items[4].id | Should Be '300'

        $fa = Join-Path $colRoot 'a.json'
        $fb = Join-Path $colRoot 'b.json'
        & $preset -Preset collection-audit -DataRoot $colData -CollectionDir 'collections' -Now $colNow -StaleDays 180 -OutFile $fa | Out-Null
        & $preset -Preset collection-audit -DataRoot $colData -CollectionDir 'collections' -Now $colNow -StaleDays 180 -OutFile $fb | Out-Null
        (Get-FileHash -LiteralPath $fa).Hash | Should Be (Get-FileHash -LiteralPath $fb).Hash
    }

    It 'prints a readable -Table summary' {
        $lines = @(& $preset -Preset collection-audit -DataRoot $colData -CollectionDir 'collections' -Now $colNow -StaleDays 180 -Top 8 -Table)
        $text = $lines -join "`n"
        $text | Should Match '\[collection-audit\] generatedAt='
        $text | Should Match 'total=6'
        $text | Should Match 'ugcSeasons=4'
        $text | Should Match 'invalid=3'
        $text | Should Match 'dormant=2'
        $text | Should Match '#1 id=600 \[folder\]'
        $text | Should Match '#6 id=100 \[ugcSeason\] media=3 fetched=3'
    }

    It 'refuses missing snapshot and OutFile inside inputs' {
        $emptyData = Join-Path $colRoot 'empty-data'
        New-Item -ItemType Directory -Path $emptyData -Force | Out-Null
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $errOut = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset collection-audit -DataRoot $emptyData -Now $colNow 2>&1 }
        finally { $ErrorActionPreference = $prevEap }
        $LASTEXITCODE | Should Not Be 0
        (@($errOut) -join ' ') | Should Match 'collections snapshot not found'

        $snapPath = Join-Path $colDir 'collected.jsonl'
        $hSnap = (Get-FileHash -LiteralPath $snapPath).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset collection-audit -DataRoot $colData -CollectionDir 'collections' -Now $colNow -OutFile $snapPath | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $snapPath).Hash | Should Be $hSnap

        $detPath = Join-Path $colDir '100.jsonl'
        $hDet = (Get-FileHash -LiteralPath $detPath).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset collection-audit -DataRoot $colData -CollectionDir 'collections' -Now $colNow -OutFile $detPath | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $detPath).Hash | Should Be $hDet
    }

    It 'treats missing mtime and duplicate ids as described' {
        $dupRoot = Join-Path $tmp 'col-dup'
        $dupData = Join-Path $dupRoot 'data'
        $dupDir = Join-Path $dupData 'collections'
        New-Item -ItemType Directory -Path $dupDir -Force | Out-Null
        $dupRows = @(
            (New-ColRow '700' 21 0 0 0 1 'No Mtime' '9007' 'UpG'),
            (New-ColRow '700' 21 0 0 0 1 'No Mtime again' '9007' 'UpG')
        )
        Write-JsonlFile (Join-Path $dupDir 'collected.jsonl') $dupRows
        $dupEnv = (@(& $preset -Preset collection-audit -DataRoot $dupData -CollectionDir 'collections' -Now $colNow) -join "`n") | ConvertFrom-Json
        $dupEnv.denominator.rawRows | Should Be 2
        $dupEnv.denominator.afterDedup | Should Be 1
        $dupEnv.summary.total | Should Be 1
        $dupEnv.summary.returned | Should Be 1
        $it700 = $dupEnv.items[0]
        $it700.updatedAt | Should Be $null
        $it700.daysSinceUpdate | Should Be $null
        $it700.dormant | Should Be $false
        $it700.suggestedActions -join ',' | Should Be 'fetch-details'
    }

    It 'flags unreadable or incomplete detail snapshots instead of keeping them' {
        $badRoot = Join-Path $tmp 'col-baddetail'
        $badData = Join-Path $badRoot 'data'
        $badDir = Join-Path $badData 'collections'
        New-Item -ItemType Directory -Path $badDir -Force | Out-Null
        $badRows = @(
            (New-ColRow '801' 21 0 0 (Get-Ts 12 20) 3 'Empty Detail' '9001' 'UpA'),
            (New-ColRow '802' 21 0 0 (Get-Ts 12 20) 2 'Bad Header' '9001' 'UpA'),
            (New-ColRow '803' 21 0 0 (Get-Ts 12 20) 2 'Media First' '9001' 'UpA'),
            (New-ColRow '804' 21 0 0 (Get-Ts 12 20) 3 'Short Detail' '9001' 'UpA'),
            (New-ColRow '805' 21 0 0 (Get-Ts 12 20) 2 'List Differs' '9001' 'UpA')
        )
        Write-JsonlFile (Join-Path $badDir 'collected.jsonl') $badRows
        [System.IO.File]::WriteAllText((Join-Path $badDir '801.jsonl'), '', (New-Object System.Text.UTF8Encoding($false)))
        [System.IO.File]::WriteAllText((Join-Path $badDir '802.jsonl'), ('not-json' + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
        Write-JsonlFile (Join-Path $badDir '803.jsonl') @(
            [ordered]@{ kind = 'media'; season_id = '803'; index = 0; pubtime = 1746000000 },
            [ordered]@{ kind = 'media'; season_id = '803'; index = 1; pubtime = 1746100000 }
        )
        Write-JsonlFile (Join-Path $badDir '804.jsonl') @(
            [ordered]@{ kind = 'season'; id = '804'; title = 'Short Detail'; media_count = 3; code = 0; message = ''; observed_at = '2026-12-25T02:00:00+08:00'; pages = 1; fetched = 1 },
            [ordered]@{ kind = 'media'; season_id = '804'; index = 0; pubtime = (Get-Ts 12 15) }
        )
        Write-JsonlFile (Join-Path $badDir '805.jsonl') @(
            [ordered]@{ kind = 'season'; id = '805'; title = 'List Differs'; media_count = 3; code = 0; message = ''; observed_at = '2026-12-25T02:00:00+08:00'; pages = 1; fetched = 3 },
            [ordered]@{ kind = 'media'; season_id = '805'; index = 0; pubtime = (Get-Ts 12 15) },
            [ordered]@{ kind = 'media'; season_id = '805'; index = 1; pubtime = (Get-Ts 12 16) },
            [ordered]@{ kind = 'media'; season_id = '805'; index = 2; pubtime = (Get-Ts 12 17) }
        )
        $badEnv = (@(& $preset -Preset collection-audit -DataRoot $badData -CollectionDir 'collections' -Now $colNow) -join "`n") | ConvertFrom-Json
        $by = @{}; foreach ($it in $badEnv.items) { $by[[string]$it.id] = $it }
        foreach ($bid in '801', '802', '803') {
            $b = $by[$bid]
            $b.details | Should Be $null
            $b.mediaFetched | Should Be $null
            $b.suggestedActions -join ',' | Should Be 'fetch-details'
        }
        ($by['802'].invalidReasons -join ' | ') | Should Match 'detail-unreadable'
        $c = $by['804']
        $c.mediaFetched | Should Be 1
        $c.mediaComplete | Should Be $false
        $c.suggestedActions -join ',' | Should Be 'refetch-details'
        $e = $by['805']
        $e.mediaFetched | Should Be 3
        $e.mediaComplete | Should Be $true
        $e.suggestedActions -join ',' | Should Be 'refetch-details'
        $s = $badEnv.summary
        $s.detailsAvailable | Should Be 2
        $s.detailsMalformed | Should Be 3
        $s.detailsIncomplete | Should Be 1
        $s.detailsMissingAmongUgcSeasons | Should Be 0
        $s.detailCountMismatch | Should Be 1
        $s.listVsDetailCountDiff | Should Be 2
        $mUn = @($badEnv.missing | Where-Object { $_.field -eq 'details.unreadable' })
        $mUn.Count | Should Be 1
        $mUn[0].affected | Should Be 3
        $mInc = @($badEnv.missing | Where-Object { $_.field -eq 'details.incomplete' })
        $mInc.Count | Should Be 1
        $mInc[0].affected | Should Be 1
    }

    It 'treats a header without parseable code or declared media_count as unusable/incomplete' {
        $hRoot = Join-Path $tmp 'col-badheader'
        $hData = Join-Path $hRoot 'data'
        $hDir = Join-Path $hData 'collections'
        New-Item -ItemType Directory -Path $hDir -Force | Out-Null
        $hRows = @(
            (New-ColRow '901' 21 0 0 (Get-Ts 12 20) 2 'No Code' '9001' 'UpA'),
            (New-ColRow '902' 21 0 0 (Get-Ts 12 20) 2 'Bad Code' '9001' 'UpA'),
            (New-ColRow '903' 21 0 0 (Get-Ts 12 20) 2 'No Declared' '9001' 'UpA')
        )
        Write-JsonlFile (Join-Path $hDir 'collected.jsonl') $hRows
        Write-JsonlFile (Join-Path $hDir '901.jsonl') @(
            [ordered]@{ kind = 'season'; id = '901'; title = 'No Code'; media_count = 2; message = ''; observed_at = '2026-12-25T02:00:00+08:00'; pages = 1; fetched = 2 },
            [ordered]@{ kind = 'media'; season_id = '901'; index = 0; pubtime = (Get-Ts 12 15) },
            [ordered]@{ kind = 'media'; season_id = '901'; index = 1; pubtime = (Get-Ts 12 16) }
        )
        Write-JsonlFile (Join-Path $hDir '902.jsonl') @(
            [ordered]@{ kind = 'season'; id = '902'; title = 'Bad Code'; media_count = 2; code = 'abc'; message = ''; observed_at = '2026-12-25T02:00:00+08:00'; pages = 1; fetched = 2 },
            [ordered]@{ kind = 'media'; season_id = '902'; index = 0; pubtime = (Get-Ts 12 15) },
            [ordered]@{ kind = 'media'; season_id = '902'; index = 1; pubtime = (Get-Ts 12 16) }
        )
        Write-JsonlFile (Join-Path $hDir '903.jsonl') @(
            [ordered]@{ kind = 'season'; id = '903'; title = 'No Declared'; code = 0; message = ''; observed_at = '2026-12-25T02:00:00+08:00'; pages = 1; fetched = 2 },
            [ordered]@{ kind = 'media'; season_id = '903'; index = 0; pubtime = (Get-Ts 12 15) },
            [ordered]@{ kind = 'media'; season_id = '903'; index = 1; pubtime = (Get-Ts 12 16) }
        )
        $hEnv = (@(& $preset -Preset collection-audit -DataRoot $hData -CollectionDir 'collections' -Now $colNow) -join "`n") | ConvertFrom-Json
        $hb = @{}; foreach ($it in $hEnv.items) { $hb[[string]$it.id] = $it }
        foreach ($hid in '901', '902') {
            $h = $hb[$hid]
            $h.details | Should Be $null
            $h.mediaFetched | Should Be $null
            $h.suggestedActions -join ',' | Should Be 'fetch-details'
            ($h.invalidReasons -join ' | ') | Should Match 'detail-unreadable'
        }
        $n = $hb['903']
        $n.details.code | Should Be 0
        $n.mediaFetched | Should Be 2
        $n.details.mediaCount | Should Be $null
        $n.mediaComplete | Should Be $false
        $n.details.complete | Should Be $false
        $n.suggestedActions -join ',' | Should Be 'refetch-details'
        $hs = $hEnv.summary
        $hs.detailsAvailable | Should Be 1
        $hs.detailsMalformed | Should Be 2
        $hs.detailsIncomplete | Should Be 1
        $hs.detailCountMismatch | Should Be 1
        $hs.listVsDetailCountDiff | Should Be 0
        $hm = @($hEnv.missing | Where-Object { $_.field -eq 'details.unreadable' })
        $hm.Count | Should Be 1
        $hm[0].affected | Should Be 2
    }
}

Describe 'preset.ps1 special-follow-seat' {
    $seatRoot = Join-Path $tmp 'seat'
    $seatData = Join-Path $seatRoot 'data'
    $seatFollow = Join-Path $seatData 'follows'
    $seatDyn = Join-Path $seatData 'dynam'
    $seatBy = Join-Path $seatDyn ([string][char]0x6309 + 'UP')
    $seatWatch = Join-Path $seatData 'upupd'
    New-Item -ItemType Directory -Path $seatFollow, $seatBy, $seatWatch -Force | Out-Null
    $seatNow = '2026-12-26T00:00:00+08:00'
    $tMar = [long]([DateTimeOffset]::new(2026, 3, 20, 0, 0, 0, [TimeSpan]::FromHours(8))).ToUnixTimeSeconds()
    $tJun = [long]([DateTimeOffset]::new(2026, 6, 1, 0, 0, 0, [TimeSpan]::FromHours(8))).ToUnixTimeSeconds()
    $tOld = [long]([DateTimeOffset]::new(2025, 6, 1, 0, 0, 0, [TimeSpan]::FromHours(8))).ToUnixTimeSeconds()
    # Build the CJK tag names from code points: this test file is BOM-less, and
    # Windows PowerShell 5.1 would decode raw CJK literals here as ANSI mojibake.
    $spTagLiteral = ([string]([char]0x7279)) + ([string]([char]0x522b)) + ([string]([char]0x5173)) + ([string]([char]0x6ce8))
    $dailyTag = ([string]([char]0x65e5)) + ([string]([char]0x5e38))
    $infoTag = ([string]([char]0x8d44)) + ([string]([char]0x8baf))

    function New-SeatMember {
        param([string]$Mid, [string]$Uname, [string]$Tag, [int]$TagId, [long]$FollowTime)
        return [ordered]@{ tagid = $TagId; tag = $Tag; mid = $Mid; uname = $Uname; follow_time = $FollowTime }
    }
    Write-JsonlFile (Join-Path $seatFollow 'members.jsonl') @(
        (New-SeatMember '5001' 'ActiveUp' $spTagLiteral -10 (Get-Ts 11 20)),
        (New-SeatMember '5002' 'IdleUp' $dailyTag -10 (Get-Ts 10 1)),
        (New-SeatMember '5003' 'MissingUp' $spTagLiteral 123 (Get-Ts 9 1)),
        (New-SeatMember '5004' 'EmptyUp' $spTagLiteral -10 (Get-Ts 12 1)),
        (New-SeatMember '5005' 'FailUp' $spTagLiteral -10 (Get-Ts 12 1)),
        (New-SeatMember '5006' 'NeverUp' $spTagLiteral -10 (Get-Ts 12 2)),
        (New-SeatMember '5001' 'ActiveUp' $infoTag 5 (Get-Ts 8 1)),
        (New-SeatMember '6001' 'CandUp' $infoTag 5 (Get-Ts 8 1)),
        (New-SeatMember '6002' 'OldCand' $infoTag 5 (Get-Ts 7 1))
    )

    function New-SeatDynRow {
        param([string]$Id, [string]$Mid, [string]$Uname, [long]$Ts, [string]$Title)
        return [ordered]@{ id = $Id; type = 'DYNAMIC_TYPE_AV'; mid = $Mid; uname = $Uname; pub_time = '2026-01-01 00:00:00'; ts = $Ts; major_type = 'MAJOR_TYPE_ARCHIVE'; additional_type = ''; title = $Title; url = ('https://t.bilibili.com/' + $Id) }
    }
    Write-JsonlFile (Join-Path $seatDyn '2026-12-20.jsonl') @(
        (New-SeatDynRow 'd1' '5001' 'ActiveUp' (Get-Ts 12 20) 'Active dyn'),
        (New-SeatDynRow 'd2' '5002' 'IdleUp' (Get-Ts 10 21) 'Idle dyn'),
        (New-SeatDynRow 'd3' '5003' 'MissingUp' $tMar 'Old dyn'),
        (New-SeatDynRow 'd5' '5005' 'FailUp' $tJun 'June dyn'),
        (New-SeatDynRow 'd6' '6001' 'CandUp' (Get-Ts 12 22) 'Candidate dyn'),
        (New-SeatDynRow 'd7' '6002' 'OldCand' $tOld 'Old candidate dyn'),
        (New-SeatDynRow 'd9' '9999' 'NotFollowed' (Get-Ts 12 23) 'Stranger dyn')
    )

    function Write-SeatSnap {
        param([string]$Mid, [bool]$Ok, [long]$LastTs, [string]$LastTitle, [int]$Code = 0, [string]$ErrorText = '', [string]$CheckedAt = '2026-12-25T20:00:00+08:00', [object[]]$Recent = @())
        $o = [ordered]@{ schema = 'bili-up-dynamics/0.1'; mid = $Mid; uname = ''; is_special = $true; checked_at = $CheckedAt; ok = $Ok; code = $Code; message = ''; error = $ErrorText; pages_fetched = 2; has_more = $false; fetched_count = @($Recent).Count; last_dynamic_at = $(if ($LastTs -gt 0) { ([DateTimeOffset]::FromUnixTimeSeconds($LastTs)).ToOffset([TimeSpan]::FromHours(8)).ToString("yyyy-MM-dd'T'HH:mm:sszzz") } else { $null }); last_dynamic_ts = $(if ($LastTs -gt 0) { $LastTs } else { $null }); last_dynamic_title = $LastTitle; last_dynamic_id = ''; recent_dynamics = @($Recent) }
        [System.IO.File]::WriteAllText((Join-Path $seatBy ($Mid + '.json')), ($o | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    }
    Write-SeatSnap -Mid '5001' -Ok $true -LastTs (Get-Ts 12 20) -LastTitle 'Active dyn' -Recent @([ordered]@{ id = 'd1'; type = 'DYNAMIC_TYPE_AV'; ts = (Get-Ts 12 20); title = 'Active dyn' })
    Write-SeatSnap -Mid '5002' -Ok $true -LastTs (Get-Ts 10 21) -LastTitle 'Idle dyn'
    Write-SeatSnap -Mid '5003' -Ok $true -LastTs $tMar -LastTitle 'Old dyn'
    Write-SeatSnap -Mid '5004' -Ok $true -LastTs 0 -LastTitle ''
    Write-SeatSnap -Mid '5005' -Ok $false -LastTs 0 -LastTitle '' -Code -352 -ErrorText 'API code -352 blocked'

    Write-JsonlFile (Join-Path $seatWatch 'updates.jsonl') @(
        [ordered]@{ time = (Get-Ts 12 20); mid = 5001; up = 'ActiveUp'; bvid = 'BV1seat00001'; title = 'Post A'; created = (Get-Ts 12 20); play = 10; url = 'https://www.bilibili.com/video/BV1seat00001' }
    )
    $seatArgs = @{ DataRoot = $seatData; FollowDir = 'follows'; DynamicDir = 'dynam'; WatchUpDir = 'upupd'; Now = $seatNow }
    $seatOut = & $preset -Preset special-follow-seat @seatArgs
    $seatEnv = (@($seatOut) -join "`n") | ConvertFrom-Json

    It 'summarises seat states, candidates and thresholds' {
        $seatEnv.schema | Should Be 'bili-preset/0.1'
        $seatEnv.preset | Should Be 'special-follow-seat'
        $seatEnv.denominator.unit | Should Be 'special-follow-seat'
        $seatEnv.denominator.specialRows | Should Be 6
        $seatEnv.denominator.otherRows | Should Be 3
        $seatEnv.denominator.rawMembers | Should Be 9
        $s = $seatEnv.summary
        $s.seats | Should Be 6
        $s.observedSeats | Should Be 4
        $s.unobservedSeats | Should Be 2
        $s.activeSeats | Should Be 1
        $s.idleSeats | Should Be 1
        $s.missingSeats | Should Be 1
        $s.observedEmptySeats | Should Be 1
        $s.vacateCandidates | Should Be 1
        $s.watchList | Should Be 1
        $s.failedCheckSeats | Should Be 1
        $s.missingSnapshotSeats | Should Be 1
        $s.staleCheckSeats | Should Be 0
        $s.candidatesActive | Should Be 1
        $s.candidatesReturned | Should Be 1
        $s.idleDays | Should Be 30
        $s.missingDays | Should Be 90
        $s.candidateDays | Should Be 30
        $s.postsTrackedSeats | Should Be 1
        $s.postsFileExists | Should Be $true
        $s.dynamicsRows | Should Be 7
        $seatEnv.dataAsOf.checkedAt | Should Be '2026-12-25T20:00:00+08:00'
        $seatEnv.dataAsOf.posts | Should Be '2026-12-20T00:00:00+08:00'
        $seatEnv.dataAsOf.dynamics | Should Not Be $null
    }

    It 'orders seats: missing, idle, unobserved, check-failed, observed-empty, active' {
        $ids = @($seatEnv.items | ForEach-Object { [string]$_.mid })
        ($ids -join ',') | Should Be '5003,5002,5006,5005,5004,5001'
    }

    It 'computes per-seat fields and actions' {
        $by = @{}; foreach ($it in $seatEnv.items) { $by[[string]$it.mid] = $it }
        $a = $by['5001']
        $a.observed | Should Be $true
        $a.dynamicState | Should Be 'active'
        $a.riskLabel | Should Be 'active'
        $a.suggestedActions -join ',' | Should Be 'keep'
        $a.followTime | Should Be (Get-Ts 11 20)
        $a.followedAt | Should Match '^2026-11-20T00:00:00\+08:00$'
        $a.daysSinceFollow | Should Be 36
        $a.checkedAt | Should Be '2026-12-25T20:00:00+08:00'
        $a.daysSinceCheck | Should Be 0
        $a.checkStale | Should Be $false
        $a.code | Should Be 0
        $a.error | Should Be $null
        $a.pagesFetched | Should Be 2
        $a.fetchedCount | Should Be 1
        $a.lastDynamicAt | Should Be '2026-12-20T00:00:00+08:00'
        $a.daysSinceLastDynamic | Should Be 6
        $a.lastDynamicTitle | Should Be 'Active dyn'
        $a.lastDynamicSource | Should Be 'snapshot'
        $a.archiveDynamicsCount | Should Be 1
        @($a.recentDynamics).Count | Should Be 1
        $a.lastPostAt | Should Be '2026-12-20T00:00:00+08:00'
        $a.daysSinceLastPost | Should Be 6
        $a.postsTracked | Should Be $true

        $b = $by['5002']
        $b.dynamicState | Should Be 'idle'
        $b.suggestedActions -join ',' | Should Be 'watch'
        $b.daysSinceLastDynamic | Should Be 66

        $c = $by['5003']
        $c.dynamicState | Should Be 'missing'
        $c.suggestedActions -join ',' | Should Be 'review-seat'

        $d = $by['5004']
        $d.observed | Should Be $true
        $d.dynamicState | Should Be 'observed-empty'
        $d.suggestedActions -join ',' | Should Be 'check-more-pages'
        $d.lastDynamicAt | Should Be $null
        $d.daysSinceLastDynamic | Should Be $null
        $d.lastDynamicSource | Should Be $null

        $e = $by['5005']
        $e.observed | Should Be $false
        $e.dynamicState | Should Be 'check-failed'
        $e.riskLabel | Should Be 'check-failed'
        $e.suggestedActions -join ',' | Should Be 'retry-collect'
        $e.code | Should Be -352
        $e.error | Should Be 'API code -352 blocked'
        $e.lastDynamicSource | Should Be 'archive'
        $e.lastDynamicTitle | Should Be 'June dyn'
        $e.daysSinceLastDynamic | Should Be 208

        $f = $by['5006']
        $f.observed | Should Be $false
        $f.dynamicState | Should Be 'unobserved'
        $f.suggestedActions -join ',' | Should Be 'collect-dynamics'
        $f.lastDynamicAt | Should Be $null
        $f.error | Should Match 'no per-UP snapshot'
    }

    It 'lists active non-special candidates and missing fields' {
        @($seatEnv.candidates).Count | Should Be 1
        $c0 = $seatEnv.candidates[0]
        [string]$c0.mid | Should Be '6001'
        $c0.uname | Should Be 'CandUp'
        $c0.daysSinceLastDynamic | Should Be 4
        $c0.lastDynamicAt | Should Be '2026-12-22T00:00:00+08:00'
        @($seatEnv.candidates | Where-Object { [string]$_.mid -eq '6002' }).Count | Should Be 0
        # 5001 also sits in a topic group, but it is a special-follow seat, so it must NOT be offered as a candidate
        @($seatEnv.candidates | Where-Object { [string]$_.mid -eq '5001' }).Count | Should Be 0
        $mb = @{}; foreach ($m in $seatEnv.missing) { $mb[[string]$m.field] = $m }
        $mb['dynamics-snapshots'].affected | Should Be 1
        $mb['dynamics-errors'].affected | Should Be 1
        $mb.ContainsKey('posts') | Should Be $false
        $mb.ContainsKey('candidates') | Should Be $false
        $w = @($seatEnv.warnings) -join ' | '
        $w | Should Match 'Read-only seat audit'
        $w | Should Match 'not proof'
        $w | Should Match 'Style-shift'
    }

    It 'honours -IdleDays / -MissingDays / -CandidateDays' {
        $alt = (@(& $preset -Preset special-follow-seat @seatArgs -IdleDays 100 -MissingDays 300 -CandidateDays 2) -join "`n") | ConvertFrom-Json
        $alt.summary.activeSeats | Should Be 2
        $alt.summary.idleSeats | Should Be 1
        $alt.summary.missingSeats | Should Be 0
        $alt.summary.vacateCandidates | Should Be 0
        $alt.summary.candidatesActive | Should Be 0
        (@($alt.missing | Where-Object { $_.field -eq 'candidates' })).Count | Should Be 1
    }

    It 'is deterministic and prints -Table' {
        $fa = Join-Path $seatRoot 'a.json'; $fb = Join-Path $seatRoot 'b.json'
        & $preset -Preset special-follow-seat @seatArgs -OutFile $fa | Out-Null
        & $preset -Preset special-follow-seat @seatArgs -OutFile $fb | Out-Null
        (Get-FileHash -LiteralPath $fa).Hash | Should Be (Get-FileHash -LiteralPath $fb).Hash
        $lines = @(& $preset -Preset special-follow-seat @seatArgs -Top 10 -Table)
        $txt = $lines -join "`n"
        $txt | Should Match '\[special-follow-seat\] generatedAt='
        $txt | Should Match 'seats=6'
        $txt | Should Match 'vacateCandidates=1'
        $txt | Should Match '#1 MissingUp \(5003\) state=missing'
        $txt | Should Match '#6 ActiveUp \(5001\) state=active'
    }

    It 'refuses an OutFile that is an input and fails loudly on missing members' {
        $mf = Join-Path $seatFollow 'members.jsonl'
        $h = (Get-FileHash -LiteralPath $mf).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset special-follow-seat -DataRoot $seatData -FollowDir 'follows' -DynamicDir 'dynam' -WatchUpDir 'upupd' -Now $seatNow -OutFile $mf 2>$null | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $mf).Hash | Should Be $h
        $sf = Join-Path $seatBy '5001.json'
        $h2 = (Get-FileHash -LiteralPath $sf).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset special-follow-seat -DataRoot $seatData -FollowDir 'follows' -DynamicDir 'dynam' -WatchUpDir 'upupd' -Now $seatNow -OutFile $sf 2>$null | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $sf).Hash | Should Be $h2

        $emptyData2 = Join-Path $seatRoot 'empty'
        New-Item -ItemType Directory -Path (Join-Path $emptyData2 'follows') -Force | Out-Null
        $prevEap2 = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try { $err2 = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset special-follow-seat -DataRoot $emptyData2 -FollowDir 'follows' -DynamicDir 'dynam' -WatchUpDir 'upupd' -Now $seatNow 2>&1 }
        finally { $ErrorActionPreference = $prevEap2 }
        $LASTEXITCODE | Should Not Be 0
        (@($err2) -join ' ') | Should Match 'members\.jsonl not found'
    }
}

Describe 'preset.ps1 special-follow-seat snapshot validation' {
    $vRoot = Join-Path $tmp 'seatv'
    $vData = Join-Path $vRoot 'data'
    $vFollow = Join-Path $vData 'follows'
    $vDyn = Join-Path $vData 'dynam'
    $vBy = Join-Path $vDyn ([string][char]0x6309 + 'UP')
    New-Item -ItemType Directory -Path $vFollow, $vBy -Force | Out-Null
    $vNow = '2026-12-26T00:00:00+08:00'
    $vTag = ([string]([char]0x7279)) + ([string]([char]0x522b)) + ([string]([char]0x5173)) + ([string]([char]0x6ce8))
    $vRows = @()
    foreach ($m in '7001', '7002', '7003', '7004', '7005', '7006', '7007', '7008', '7009') {
        $vRows += [ordered]@{ tagid = -10; tag = $vTag; mid = $m; uname = ('Seat' + $m); follow_time = (Get-Ts 10 1) }
    }
    Write-JsonlFile (Join-Path $vFollow 'members.jsonl') $vRows
    Write-JsonlFile (Join-Path $vDyn '2026-12-20.jsonl') @(
        [ordered]@{ id = 'vd2'; type = 'DYNAMIC_TYPE_AV'; mid = '7002'; uname = 'Seat7002'; pub_time = ''; ts = (Get-Ts 12 20); major_type = ''; additional_type = ''; title = 'recent for bad schema'; url = 'https://t.bilibili.com/vd2' },
        [ordered]@{ id = 'vd3'; type = 'DYNAMIC_TYPE_AV'; mid = '7003'; uname = 'Seat7003'; pub_time = ''; ts = (Get-Ts 12 20); major_type = ''; additional_type = ''; title = 'recent for wrong mid'; url = 'https://t.bilibili.com/vd3' },
        [ordered]@{ id = 'vd4'; type = 'DYNAMIC_TYPE_AV'; mid = '7004'; uname = 'Seat7004'; pub_time = ''; ts = (Get-Ts 6 1); major_type = ''; additional_type = ''; title = 'old for string ok'; url = 'https://t.bilibili.com/vd4' },
        [ordered]@{ id = 'vd8'; type = 'DYNAMIC_TYPE_AV'; mid = '7008'; uname = 'Seat7008'; pub_time = ''; ts = (Get-Ts 6 1); major_type = ''; additional_type = ''; title = 'old without snapshot'; url = 'https://t.bilibili.com/vd8' },
        [ordered]@{ id = 'vd9'; type = 'DYNAMIC_TYPE_AV'; mid = '7009'; uname = 'Seat7009'; pub_time = ''; ts = (Get-Ts 6 1); major_type = ''; additional_type = ''; title = 'old after failed check'; url = 'https://t.bilibili.com/vd9' }
    )
    function New-ValSnap {
        param([string]$Mid, $Ok, [string]$CheckedAt = '2026-12-25T20:00:00+08:00', $LastTs = $null, [string]$Schema = 'bili-up-dynamics/0.1')
        return [ordered]@{ schema = $Schema; mid = $Mid; uname = ''; is_special = $true; checked_at = $CheckedAt; ok = $Ok; code = 0; message = ''; error = ''; pages_fetched = 1; has_more = $false; fetched_count = 1; last_dynamic_at = $null; last_dynamic_ts = $LastTs; last_dynamic_title = ''; last_dynamic_id = ''; recent_dynamics = @() }
    }
    function Write-ValSnap {
        param([string]$Name, $Obj)
        [System.IO.File]::WriteAllText((Join-Path $vBy ($Name + '.json')), ($Obj | ConvertTo-Json -Depth 6), (New-Object System.Text.UTF8Encoding($false)))
    }
    Write-ValSnap '7001' (New-ValSnap -Mid '7001' -Ok $true -LastTs (Get-Ts 12 20))
    Write-ValSnap '7002' (New-ValSnap -Mid '7002' -Ok $true -LastTs (Get-Ts 12 20) -Schema 'bili-up-dynamics/9.9')
    $bad3 = New-ValSnap -Mid '9999' -Ok $true -LastTs (Get-Ts 12 20); Write-ValSnap '7003' $bad3
    Write-ValSnap '7004' (New-ValSnap -Mid '7004' -Ok 'true' -LastTs (Get-Ts 12 20))
    Write-ValSnap '7005' (New-ValSnap -Mid '7005' -Ok $true -CheckedAt 'not-a-date' -LastTs (Get-Ts 12 20))
    Write-ValSnap '7006' (New-ValSnap -Mid '7006' -Ok $true -LastTs -5)
    Write-ValSnap '7007' (New-ValSnap -Mid '7007' -Ok $true -LastTs 'abc')
    $bad9 = New-ValSnap -Mid '7009' -Ok $false; $bad9['code'] = -352; $bad9['error'] = 'API code -352 blocked'; $bad9['last_dynamic_ts'] = $null
    Write-ValSnap '7009' $bad9

    $vArgs = @{ DataRoot = $vData; FollowDir = 'follows'; DynamicDir = 'dynam'; Now = $vNow }
    $vEnv = (@(& $preset -Preset special-follow-seat @vArgs) -join "`n") | ConvertFrom-Json
    $vBy2 = @{}; foreach ($it in $vEnv.items) { $vBy2[[string]$it.mid] = $it }

    It 'rejects snapshots whose JSON is valid but whose semantics are not' {
        foreach ($id in '7002', '7003', '7004', '7005', '7006', '7007') {
            $x = $vBy2[$id]
            $x.observed | Should Be $false
            ([string]$x.error) | Should Match 'unreadable or invalid'
        }
        $vBy2['7002'].dynamicState | Should Be 'check-failed'
        $vBy2['7002'].suggestedActions -join ',' | Should Be 'retry-collect'
        $vBy2['7002'].code | Should Be $null
        $vBy2['7002'].lastDynamicSource | Should Be 'archive'
        $vBy2['7003'].dynamicState | Should Be 'check-failed'
        $vBy2['7004'].dynamicState | Should Be 'check-failed'
        $vBy2['7005'].dynamicState | Should Be 'unobserved'
        $vBy2['7005'].suggestedActions -join ',' | Should Be 'collect-dynamics'
        $vBy2['7006'].dynamicState | Should Be 'unobserved'
        $vBy2['7007'].dynamicState | Should Be 'unobserved'
        $vBy2['7001'].observed | Should Be $true
        $vBy2['7001'].dynamicState | Should Be 'active'
    }

    It 'counts failedCheckSeats by state and keeps cause counters separate' {
        $s = $vEnv.summary
        $s.seats | Should Be 9
        $s.observedSeats | Should Be 1
        $s.unobservedSeats | Should Be 8
        $s.activeSeats | Should Be 1
        $s.failedCheckSeats | Should Be 5
        $s.failedSnapshots | Should Be 7
        $s.missingSnapshotSeats | Should Be 1
        $vBy2['7008'].observed | Should Be $false
        $vBy2['7008'].dynamicState | Should Be 'check-failed'
        $vBy2['7008'].suggestedActions -join ',' | Should Be 'retry-collect'
        ([string]$vBy2['7008'].error) | Should Match 'no per-UP snapshot'
        $vBy2['7009'].observed | Should Be $false
        $vBy2['7009'].code | Should Be -352
        $vBy2['7009'].error | Should Be 'API code -352 blocked'
        $vBy2['7009'].dynamicState | Should Be 'check-failed'
        $mb = @{}; foreach ($m in $vEnv.missing) { $mb[[string]$m.field] = $m }
        $mb['dynamics-snapshots'].affected | Should Be 1
        $mb['dynamics-errors'].affected | Should Be 7
    }
}

Describe 'preset.ps1 output safety and parameters' {
    $edgeRoot3 = Join-Path $tmp 'edge3'
    $edgeData3 = Join-Path $edgeRoot3 'data'
    $edgeFav3 = Join-Path $edgeData3 'fav'
    $edgeHist3 = Join-Path $edgeData3 'hist'
    New-Item -ItemType Directory -Path $edgeFav3 -Force | Out-Null
    New-Item -ItemType Directory -Path $edgeHist3 -Force | Out-Null
    Write-JsonlFile (Join-Path $edgeFav3 'fav.jsonl') @(
        (New-FixtureRow 1 'F1' $null 'BVsafe' 1 'Safe row' 300 $recent $false '' $false 50000 5000 '2026-12-20 00:00:00')
    )
    Write-JsonlFile (Join-Path $edgeHist3 '2026-12.jsonl') @(
        (New-HistoryRow 'BVsafe' 1 'Game' 'Safe row' (Get-Ts 12 20 10) 0.5)
    )
    $master = Join-Path $edgeFav3 'fav.jsonl'
    $monthFile = Join-Path $edgeHist3 '2026-12.jsonl'

    It 'refuses an OutFile inside DataRoot without creating it' {
        $inside = Join-Path $edgeData3 'inside-out.json'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset fav-folder-audit -DataRoot $edgeData3 -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Now $favNow -OutFile $inside | Out-Null
        $LASTEXITCODE | Should Be 2
        Test-Path -LiteralPath $inside | Should Be $false
    }

    It 'refuses an OutFile that is an input file and leaves it byte-identical' {
        $hMaster = (Get-FileHash -LiteralPath $master).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset fav-folder-audit -DataRoot $edgeData3 -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Now $favNow -OutFile $master | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $master).Hash | Should Be $hMaster

        $hMonth = (Get-FileHash -LiteralPath $monthFile).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset weekly-topics -DataRoot $edgeData3 -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Window '7d' -Now $wkNow -OutFile $monthFile | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $monthFile).Hash | Should Be $hMonth
    }

    It 'accepts an OutFile outside DataRoot' {
        $okOut = Join-Path $edgeRoot3 'ok.json'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset fav-folder-audit -DataRoot $edgeData3 -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Now $favNow -OutFile $okOut | Out-Null
        $LASTEXITCODE | Should Be 0
        Test-Path -LiteralPath $okOut | Should Be $true
    }

    It 'rejects out-of-range numeric parameters' {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset weekly-topics -DataRoot $edgeData3 -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Top 0 -Now $wkNow | Out-Null
        $LASTEXITCODE | Should Not Be 0
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset fav-folder-audit -DataRoot $edgeData3 -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -StaleDays 0 -Now $favNow | Out-Null
        $LASTEXITCODE | Should Not Be 0
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $preset -Preset weekly-topics -DataRoot $edgeData3 -FavDir 'fav' -HistoryDir 'hist' -MasterFile 'fav.jsonl' -Examples 0 -Now $wkNow | Out-Null
        $LASTEXITCODE | Should Not Be 0
    }

    AfterAll {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    }
}
