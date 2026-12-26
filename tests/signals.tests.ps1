#requires -version 5.1
<#
  Behaviour tests for signals.ps1 (behavioural signal layer, schema bili-signals/0.1).

  Fixtures are plain ASCII and live under $env:TEMP; the real archive is never read.
  signals.ps1 is read-only: output files are written OUTSIDE the fixture DataRoot.

  Gate: run through tests\run.ps1 (it sums FailedCount and exits 1 on failure).
  Running this file directly with powershell -File only prints per-test lines:
  Pester 3 does not turn Should failures into a non-zero process exit code.
  The fixture directory is removed by the last Describe below.
#>

$root = Split-Path -Parent $PSScriptRoot
$signals = Join-Path $root 'scripts\ai\signals.ps1'
$tmp = Join-Path $env:TEMP ('bili-signals-' + [guid]::NewGuid().ToString('N'))
$data = Join-Path $tmp 'data'
$hist = Join-Path $data 'hist'
$fav = Join-Path $data 'fav'
$out1 = Join-Path $tmp 'signals-out.json'
$out2 = Join-Path $tmp 'signals-out2.json'
New-Item -ItemType Directory -Path $hist, $fav -Force | Out-Null

function Get-Ts {
    param([int]$Day, [int]$Hour = 0, [int]$Minute = 0)
    $o = [DateTimeOffset]::new(2026, 12, $Day, $Hour, $Minute, 0, [TimeSpan]::FromHours(8))
    return [long]$o.ToUnixTimeSeconds()
}

function Write-JsonlFile {
    param([string]$Path, $Rows)
    $lines = @()
    foreach ($r in $Rows) { $lines += ($r | ConvertTo-Json -Depth 8 -Compress) }
    [System.IO.File]::WriteAllLines($Path, [string[]]$lines, (New-Object System.Text.UTF8Encoding($false)))
}

function New-WatchRow {
    param([string]$Bv, [int]$Day, [int]$Hour, [double]$Completion, [string]$Title, [int]$Progress = 95, [int]$Duration = 100)
    return [ordered]@{
        view_at = (Get-Ts $Day $Hour); bvid = $Bv; aid = 1; title = $Title; author = 'UP'
        tag = 'Test'; duration = $Duration; progress = $Progress; completion = $Completion
        business = 'archive'
    }
}

$bvWatch = 'BV1WATCH0001'
$bvLike = 'BV1LIKE00001'
$bvCoin = 'BV1COIN00001'
$bvFav = 'BV1FAV000001'
$bvZero = 'BV1ZERO00001'
$bvLater = 'BV1LATER0001'
$bvLoop = 'BV1LOOP00001'
$bvNoise = 'BV1NOISE0001'
$bvRemove = 'BV1REMOV0001'

# --- history: 10 valid watch rows + 1 non-video row + 2 bad rows -----------------
$histFile = Join-Path $hist '2026-12.jsonl'
Write-JsonlFile $histFile @(
    (New-WatchRow $bvWatch 1 10 0.95 'Watched across two days' 95 100),
    (New-WatchRow $bvWatch 2 11 0.60 'Watched across two days' 60 100),
    (New-WatchRow $bvLike 1 10 0.30 'Liked video' 30 100),
    (New-WatchRow $bvZero 1 10 0.02 'Barely opened' 2 100),
    (New-WatchRow $bvLoop 1  9 0.95 'Looped video' 95 100),
    (New-WatchRow $bvLoop 1 10 0.95 'Looped video' 95 100),
    (New-WatchRow $bvLoop 1 11 0.95 'Looped video' 95 100),
    (New-WatchRow $bvNoise 1  9 0.01 'Autoplay noise' 1 100),
    (New-WatchRow $bvNoise 1 10 0.01 'Autoplay noise' 1 100),
    (New-WatchRow $bvNoise 1 11 0.01 'Autoplay noise' 1 100),
    [ordered]@{ view_at = (Get-Ts 1 10); bvid = 'cv123456'; title = 'Column row'; author = 'UP'; duration = 0; progress = 0 },
    [ordered]@{ view_at = 0; bvid = 'BV1BAD0000001'; title = 'Bad time'; author = 'UP'; duration = 100; progress = 1 }
)
[System.IO.File]::AppendAllText($histFile, "{not json`n", (New-Object System.Text.UTF8Encoding($false)))

# --- watch-later snapshot ---------------------------------------------------------
Write-JsonlFile (Join-Path $hist 'wl.jsonl') @(
    [ordered]@{ bvid = $bvLater; title = 'Saved for later'; add_at = (Get-Ts 1 12); owner = [ordered]@{ name = 'UP' }; duration = 120; progress = 0 }
)

# --- favorites master ---------------------------------------------------------------
Write-JsonlFile (Join-Path $fav 'fav.jsonl') @(
    [ordered]@{ bvid = $bvFav; title = 'Favorited video'; upper = 'UP'; fav_time = '2026-12-01 12:00:00'; folder = 'FolderA'; folder_id = 1; invalid = $false }
)

# --- extension export (interaction events) --------------------------------------------
$exp = Join-Path $tmp 'bili-impression-full-test.json'
$expObj = [ordered]@{
    exportedAt = '2026-12-20T10:00:00+08:00'
    interactions = @(
        [ordered]@{ type = 'like'; action = 'add'; bvid = $bvLike; at = (1764550000 * 1000) },
        [ordered]@{ type = 'coin'; action = 'add'; bvid = $bvCoin; at = (1764550000 * 1000); multiply = 2 },
        [ordered]@{ type = 'like'; action = 'add'; bvid = $bvRemove; at = (1764550000 * 1000) },
        [ordered]@{ type = 'like'; action = 'remove'; bvid = $bvRemove; at = (1764550005 * 1000) },
        [ordered]@{ type = 'like'; action = 'add'; bvid = 'cv999'; at = (1764550000 * 1000) }
    )
}
[System.IO.File]::WriteAllText($exp, ($expObj | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))

$common = @{ DataRoot = $data; HistoryDir = 'hist'; FavDir = 'fav'; MasterFile = 'fav.jsonl'; WatchLaterFile = 'wl.jsonl'; ExportFile = $exp; Top = 50 }

# --- run once, write outside DataRoot ---------------------------------------------------
& $signals @common -OutFile $out1 | Out-Null
$envl = [System.IO.File]::ReadAllText($out1, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$by = @{}
foreach ($it in $envl.items) { $by[$it.bvid] = $it }

Describe 'signals.ps1 with an extension export' {
    It 'builds the envelope and summary counts' {
        $envl.schema | Should Be 'bili-signals/0.1'
        [int]$envl.summary.videos | Should Be 9
        [int]$envl.itemsTotal | Should Be 9
        @($envl.items).Count | Should Be 9
        [int]$envl.summary.grades.L0 | Should Be 2
        [int]$envl.summary.grades.L1 | Should Be 1
        [int]$envl.summary.grades.L2 | Should Be 1
        [int]$envl.summary.grades.L3 | Should Be 2
        [int]$envl.summary.grades.L4 | Should Be 3
        [int]$envl.summary.grades.L5 | Should Be 0
        [int]$envl.summary.loopSuspected | Should Be 1
        [int]$envl.summary.autoplayNoiseSuspected | Should Be 1
        [int]$envl.summary.likedVideos | Should Be 2
        [int]$envl.summary.coinVideos | Should Be 1
        [int]$envl.summary.favoritedVideos | Should Be 1
        [int]$envl.summary.watchLaterVideos | Should Be 1
        [int]$envl.summary.revisitVideos | Should Be 1
        $envl.summary.interactionSignalsKnown | Should Be $true
        @($envl.missing).Count | Should Be 0
    }

    It 'counts interaction events and skips non-video ids' {
        $ev = $envl.summary.interactionEvents
        [int]$ev.likeAdd | Should Be 2
        [int]$ev.likeRemove | Should Be 1
        [int]$ev.coinAdd | Should Be 1
        [int]$ev.coinRemove | Should Be 0
        [int]$ev.favoriteAdd | Should Be 0
        [int]$ev.favoriteRemove | Should Be 0
    }

    It 'reports history source counters honestly' {
        $h = @($envl.sources | Where-Object { $_.name -eq 'history' })[0]
        [int]$h.files | Should Be 1
        [int]$h.rows | Should Be 10
        [int]$h.nonVideoRowsSkipped | Should Be 1
        [int]$h.badLines | Should Be 2
    }

    It 'orders items by score desc, grade desc, bvid asc' {
        $order = (@($envl.items | ForEach-Object { $_.bvid }) -join ',')
        $order | Should Be ($bvCoin + ',' + $bvWatch + ',' + $bvFav + ',' + $bvLike + ',' + $bvRemove + ',' + $bvLoop + ',' + $bvLater + ',' + $bvNoise + ',' + $bvZero)
    }

    It 'treats cross-day effective watch as L4 with revisit and no loop' {
        $it = $by[$bvWatch]
        $it.grade | Should Be 'L4'
        [int]$it.score | Should Be 4
        $v = $it.vector
        [int]$v.watchRows | Should Be 2
        [int]$v.watchDays | Should Be 2
        [int]$v.effectiveWatchDays | Should Be 2
        [double]$v.maxCompletion | Should Be 0.95
        $v.completionKnown | Should Be $true
        $v.revisit | Should Be $true
        $v.loopSuspected | Should Be $false
        $v.autoplayNoiseSuspected | Should Be $false
        $v.likedEver | Should Be $false
        $v.coinEver | Should Be $false
        $v.favoriteEver | Should Be $false
        $v.favoriteNow | Should Be $false
        $v.firstViewAt | Should Be '2026-12-01T10:00:00+08:00'
        $v.lastViewAt | Should Be '2026-12-02T11:00:00+08:00'
    }

    It 'gives a liked watch L3 and counts the like' {
        $it = $by[$bvLike]
        $it.grade | Should Be 'L3'
        [int]$it.score | Should Be 3
        $v = $it.vector
        $v.likedEver | Should Be $true
        $v.likedNow | Should Be $true
        [int]$v.likeAdds | Should Be 1
        [int]$v.likeRemoves | Should Be 0
        [int]$v.watchRows | Should Be 1
    }

    It 'keeps likedEver true but likedNow false when the last like event was a remove' {
        $it = $by[$bvRemove]
        $it.grade | Should Be 'L3'
        [int]$it.score | Should Be 2
        $v = $it.vector
        $v.likedEver | Should Be $true
        $v.likedNow | Should Be $false
        [int]$v.likeAdds | Should Be 1
        [int]$v.likeRemoves | Should Be 1
    }

    It 'gives a coin-only video L4 with coinTotal from multiply and no invented completion' {
        $it = $by[$bvCoin]
        $it.grade | Should Be 'L4'
        [int]$it.score | Should Be 5
        $v = $it.vector
        $v.coinEver | Should Be $true
        [int]$v.coinTotal | Should Be 2
        [int]$v.watchRows | Should Be 0
        $v.maxCompletion | Should Be $null
        $v.completionKnown | Should Be $false
    }

    It 'takes favorite membership from the master table' {
        $it = $by[$bvFav]
        $it.grade | Should Be 'L4'
        [int]$it.score | Should Be 3
        $v = $it.vector
        $v.favoriteEver | Should Be $true
        $v.favoriteNow | Should Be $true
        $v.favoriteFromMaster | Should Be $true
        $v.favTime | Should Be '2026-12-01T12:00:00+08:00'
        [int]$v.watchRows | Should Be 0
    }

    It 'gives a barely opened video L0 with zero points' {
        $it = $by[$bvZero]
        $it.grade | Should Be 'L0'
        [int]$it.score | Should Be 0
        [double]$it.vector.maxCompletion | Should Be 0.02
    }

    It 'gives a watch-later-only video L1 with the watchLater point' {
        $it = $by[$bvLater]
        $it.grade | Should Be 'L1'
        [int]$it.score | Should Be 1
        $v = $it.vector
        $v.watchLater | Should Be $true
        $v.watchLaterAddedAt | Should Be '2026-12-01T12:00:00+08:00'
        $v.maxCompletion | Should Be $null
        [int]$v.watchRows | Should Be 0
    }

    It 'flags a three-session full-watch day as loopSuspected and halves watch points' {
        $it = $by[$bvLoop]
        $it.grade | Should Be 'L2'
        [int]$it.score | Should Be 1
        $v = $it.vector
        $v.loopSuspected | Should Be $true
        @($v.loopDays).Count | Should Be 1
        @($v.loopDays)[0] | Should Be '2026-12-01'
        [int]$v.watchRows | Should Be 3
        [int]$v.watchDays | Should Be 1
        [int]$v.effectiveWatchDays | Should Be 1
        $v.autoplayNoiseSuspected | Should Be $false
    }

    It 'flags a three-session near-zero day as autoplayNoiseSuspected and keeps L0' {
        $it = $by[$bvNoise]
        $it.grade | Should Be 'L0'
        [int]$it.score | Should Be 0
        $v = $it.vector
        $v.autoplayNoiseSuspected | Should Be $true
        @($v.noiseDays).Count | Should Be 1
        @($v.noiseDays)[0] | Should Be '2026-12-01'
        $v.loopSuspected | Should Be $false
        [int]$v.watchDays | Should Be 1
    }
}

Describe 'signals.ps1 without an extension export' {
    $outNoExt = Join-Path $tmp 'signals-noext.json'
    $noExt = @{ DataRoot = $data; HistoryDir = 'hist'; FavDir = 'fav'; MasterFile = 'fav.jsonl'; WatchLaterFile = 'wl.jsonl'; ExportFile = 'none'; Top = 50 }
    & $signals @noExt -OutFile $outNoExt | Out-Null
    $e2 = [System.IO.File]::ReadAllText($outNoExt, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    $by2 = @{}
    foreach ($it in $e2.items) { $by2[$it.bvid] = $it }

    It 'marks interaction signals unknown instead of zero' {
        $e2.summary.interactionSignalsKnown | Should Be $false
        @($e2.missing).Count | Should Be 1
        $e2.missing[0].signal | Should Match 'interactions'
    }

    It 'keeps liked/coin fields null and falls back to watch-based grades' {
        [int]$e2.summary.videos | Should Be 7
        $by2[$bvCoin] | Should Be $null
        $by2[$bvRemove] | Should Be $null

        $lk = $by2[$bvLike]
        $lk.grade | Should Be 'L1'
        [int]$lk.score | Should Be 1
        $lk.vector.likedEver | Should Be $null
        $lk.vector.likedNow | Should Be $null
        $lk.vector.likeAdds | Should Be $null
        $lk.vector.coinEver | Should Be $null
        $lk.vector.coinTotal | Should Be $null

        $by2[$bvZero].grade | Should Be 'L0'
    }

    It 'keeps master favorites and watch-later evidence when the export is absent' {
        $fv = $by2[$bvFav]
        $fv.grade | Should Be 'L4'
        [int]$fv.score | Should Be 3
        $fv.vector.favoriteEver | Should Be $true
        $fv.vector.favoriteNow | Should Be $true
        $fv.vector.favoriteAdds | Should Be $null

        $lt = $by2[$bvLater]
        $lt.grade | Should Be 'L1'
        [int]$lt.score | Should Be 1
        $lt.vector.watchLater | Should Be $true
    }
}

Describe 'signals.ps1 output safety, table and determinism' {
    It 'writes UTF-8 without BOM' {
        $bytes = [System.IO.File]::ReadAllBytes($out1)
        $bytes.Length | Should BeGreaterThan 100
        (($bytes[0] -eq 0xEF) -and ($bytes[1] -eq 0xBB) -and ($bytes[2] -eq 0xBF)) | Should Be $false
        $bytes[0] | Should Be ([byte]0x7B)
    }

    It 'is deterministic across runs (ignoring generatedAt)' {
        & $signals @common -OutFile $out2 | Out-Null
        $e2 = [System.IO.File]::ReadAllText($out2, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        ($e2.items | ConvertTo-Json -Depth 12) | Should Be ($envl.items | ConvertTo-Json -Depth 12)
        ($e2.summary | ConvertTo-Json -Depth 8) | Should Be ($envl.summary | ConvertTo-Json -Depth 8)
    }

    It 'prints a readable -Table header and ranked rows' {
        $t = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $signals -DataRoot $data -HistoryDir 'hist' -FavDir 'fav' -MasterFile 'fav.jsonl' -WatchLaterFile 'wl.jsonl' -ExportFile $exp -Table 2>&1
        $LASTEXITCODE | Should Be 0
        $t[0] | Should Match '^\[signals\] '
        $t[0] | Should Match 'videos=9 '
        $t[0] | Should Match 'interactionsKnown=True'
        $t[1] | Should Match ('^#1 L4 score=5 ' + $bvCoin)
    }

    It 'refuses an OutFile inside DataRoot without creating it' {
        $inside = Join-Path $data 'inside-signals.json'
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $signals -DataRoot $data -HistoryDir 'hist' -FavDir 'fav' -MasterFile 'fav.jsonl' -WatchLaterFile 'wl.jsonl' -ExportFile $exp -OutFile $inside | Out-Null
        $LASTEXITCODE | Should Be 2
        Test-Path -LiteralPath $inside | Should Be $false
    }

    It 'refuses an OutFile that is an input file and leaves it byte-identical' {
        $master = Join-Path $fav 'fav.jsonl'
        $h = (Get-FileHash -LiteralPath $master).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $signals -DataRoot $data -HistoryDir 'hist' -FavDir 'fav' -MasterFile 'fav.jsonl' -WatchLaterFile 'wl.jsonl' -ExportFile $exp -OutFile $master | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $master).Hash | Should Be $h
    }
}

# ============================================================================
#  derivation branches: completion derivation, bands, session rules, favorite/coin events
# ============================================================================
$root2 = Join-Path $tmp 'branches'
$data2 = Join-Path $root2 'data'
$hist2 = Join-Path $data2 'hist'
$fav2 = Join-Path $data2 'fav'
New-Item -ItemType Directory -Path $hist2, $fav2 -Force | Out-Null

function New-Row2 {
    param([string]$Bv, [int]$Day, [int]$Hour, [double]$Progress, [int]$Duration, $Completion = $null)
    $o = [ordered]@{
        view_at = (Get-Ts $Day $Hour); bvid = $Bv; aid = 2; title = 'branch video'; author = 'UP'
        tag = 'Test'; duration = $Duration; progress = $Progress; business = 'archive'
    }
    if ($null -ne $Completion) { $o['completion'] = $Completion }
    return $o
}

$bvDerive = 'BV1DERIV0001'
$bvNullCmp = 'BV1NULLC0001'
$bvBand = 'BV1BAND00001'
$bvProgLoop = 'BV1PRGLP0001'
$bvOneSess = 'BV1ONESES001'
$bvFavAdd = 'BV1FAVAD0001'
$bvCoinDflt = 'BV1COIND0001'
$bvCoinRem = 'BV1COINR0001'

Write-JsonlFile (Join-Path $hist2 '2026-12.jsonl') @(
    # completion omitted: duration 120, progress 60 -> derived 0.5 -> L2, watchPoints 2
    (New-Row2 $bvDerive 1 10 60 120 $null),
    # completion omitted and duration 0: completion stays unknown -> L1 (not L0, not watched)
    (New-Row2 $bvNullCmp 1 10 0 0 $null),
    # 0.7 band: L2, watchPoints 2
    (New-Row2 $bvBand 1 10 70 100 0.7),
    # progress-restart sessions (same timestamp, gap 0): rows 1,2,3,4 -> 3 sessions at full -> loop
    (New-Row2 $bvProgLoop 3 10 100 100 0.95),
    (New-Row2 $bvProgLoop 3 10 10 100 0.95),
    (New-Row2 $bvProgLoop 3 10 100 100 0.95),
    (New-Row2 $bvProgLoop 3 10 10 100 0.95),
    # identical spacing but continuous progress: one session -> not loop
    (New-Row2 $bvOneSess 3 10 100 100 0.95),
    (New-Row2 $bvOneSess 3 10 100 100 0.95),
    (New-Row2 $bvOneSess 3 10 100 100 0.95)
)

$exp2 = Join-Path $root2 'bili-impression-full-branch.json'
$expObj2 = [ordered]@{
    exportedAt = '2026-12-20T10:00:00+08:00'
    interactions = @(
        [ordered]@{ type = 'favorite'; action = 'add'; bvid = $bvFavAdd; at = (1764550000 * 1000) },
        [ordered]@{ type = 'favorite'; action = 'remove'; bvid = $bvFavAdd; at = (1764550010 * 1000) },
        [ordered]@{ type = 'coin'; action = 'add'; bvid = $bvCoinDflt; at = (1764550000 * 1000) },
        [ordered]@{ type = 'coin'; action = 'add'; bvid = $bvCoinRem; at = (1764550000 * 1000); multiply = 2 },
        [ordered]@{ type = 'coin'; action = 'remove'; bvid = $bvCoinRem; at = (1764550020 * 1000) }
    )
}
[System.IO.File]::WriteAllText($exp2, ($expObj2 | ConvertTo-Json -Depth 8), (New-Object System.Text.UTF8Encoding($false)))

$out3 = Join-Path $root2 'signals-branches.json'
$common2 = @{ DataRoot = $data2; HistoryDir = 'hist'; FavDir = 'fav'; MasterFile = 'fav.jsonl'; WatchLaterFile = 'wl.jsonl'; ExportFile = $exp2; Top = 50 }
& $signals @common2 -OutFile $out3 | Out-Null
$e3 = [System.IO.File]::ReadAllText($out3, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
$by3 = @{}
foreach ($it in $e3.items) { $by3[$it.bvid] = $it }

Describe 'signals.ps1 derivation branches' {
    It 'derives completion from progress/duration when completion is absent' {
        $it = $by3[$bvDerive]
        $it.grade | Should Be 'L2'
        [int]$it.score | Should Be 2
        $v = $it.vector
        [double]$v.maxCompletion | Should Be 0.5
        $v.completionKnown | Should Be $true
        [int]$v.effectiveWatchDays | Should Be 1
    }

    It 'keeps completion unknown when it cannot be derived (never 0, never L0)' {
        $it = $by3[$bvNullCmp]
        $it.grade | Should Be 'L1'
        [int]$it.score | Should Be 0
        $v = $it.vector
        $v.maxCompletion | Should Be $null
        $v.completionKnown | Should Be $false
    }

    It 'scores the 0.5-0.9 band as L2 with two watch points' {
        $it = $by3[$bvBand]
        $it.grade | Should Be 'L2'
        [int]$it.score | Should Be 2
        [double]$it.vector.maxCompletion | Should Be 0.7
    }

    It 'starts a new session when progress falls back by more than 15s within the gap window' {
        $it = $by3[$bvProgLoop]
        $it.grade | Should Be 'L2'
        [int]$it.score | Should Be 1
        $v = $it.vector
        $v.loopSuspected | Should Be $true
        @($v.loopDays).Count | Should Be 1
        [int]$v.watchRows | Should Be 4
        [int]$v.watchDays | Should Be 1
        [int]$v.effectiveWatchDays | Should Be 1
    }

    It 'keeps continuous short-gap rows in one session and does not flag a loop' {
        $it = $by3[$bvOneSess]
        $it.grade | Should Be 'L2'
        [int]$it.score | Should Be 3
        $v = $it.vector
        $v.loopSuspected | Should Be $false
        [int]$v.watchRows | Should Be 3
        [int]$v.watchDays | Should Be 1
        [int]$v.effectiveWatchDays | Should Be 1
    }

    It 'handles extension favorite add/remove events without a master row' {
        $it = $by3[$bvFavAdd]
        $it.grade | Should Be 'L4'
        [int]$it.score | Should Be 3
        $v = $it.vector
        $v.favoriteEver | Should Be $true
        $v.favoriteNow | Should Be $false
        [int]$v.favoriteAdds | Should Be 1
        [int]$v.favoriteRemoves | Should Be 1
        $v.favoriteFromMaster | Should Be $false
        [int]$v.watchRows | Should Be 0
    }

    It 'defaults coin multiply to 1 and keeps coinTotal at adds when a remove follows' {
        $cd = $by3[$bvCoinDflt]
        $cd.grade | Should Be 'L4'
        [int]$cd.score | Should Be 5
        $cd.vector.coinEver | Should Be $true
        [int]$cd.vector.coinTotal | Should Be 1
        [int]$cd.vector.coinAdds | Should Be 1

        $cr = $by3[$bvCoinRem]
        $cr.grade | Should Be 'L4'
        [int]$cr.score | Should Be 5
        [int]$cr.vector.coinTotal | Should Be 2
        [int]$cr.vector.coinAdds | Should Be 1
        [int]$cr.vector.coinRemoves | Should Be 1
    }

    It 'summarizes the branch fixture counts' {
        [int]$e3.summary.videos | Should Be 8
        [int]$e3.summary.grades.L0 | Should Be 0
        [int]$e3.summary.grades.L1 | Should Be 1
        [int]$e3.summary.grades.L2 | Should Be 4
        [int]$e3.summary.grades.L3 | Should Be 0
        [int]$e3.summary.grades.L4 | Should Be 3
        [int]$e3.summary.loopSuspected | Should Be 1
        [int]$e3.summary.favoritedVideos | Should Be 1
        [int]$e3.summary.coinVideos | Should Be 2
        [int]$e3.summary.interactionEvents.favoriteAdd | Should Be 1
        [int]$e3.summary.interactionEvents.favoriteRemove | Should Be 1
        [int]$e3.summary.interactionEvents.coinAdd | Should Be 2
        [int]$e3.summary.interactionEvents.coinRemove | Should Be 1
        [int]$e3.summary.interactionEvents.likeAdd | Should Be 0
    }
}

Describe 'signals.ps1 Top, auto-discovery and extra OutFile guards' {
    It 'limits items to -Top while itemsTotal reports all videos' {
        $outTop = Join-Path $root2 'signals-top.json'
        $c3 = @{ DataRoot = $data; HistoryDir = 'hist'; FavDir = 'fav'; MasterFile = 'fav.jsonl'; WatchLaterFile = 'wl.jsonl'; ExportFile = $exp }
        & $signals @c3 -Top 3 -OutFile $outTop | Out-Null
        $et = [System.IO.File]::ReadAllText($outTop, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        [int]$et.itemsTotal | Should Be 9
        (@($et.items)).Count | Should Be 3
        (@($et.items | ForEach-Object { $_.bvid }) -join ',') | Should Be ($bvCoin + ',' + $bvWatch + ',' + $bvFav)

        $t = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $signals -DataRoot $data -HistoryDir 'hist' -FavDir 'fav' -MasterFile 'fav.jsonl' -WatchLaterFile 'wl.jsonl' -ExportFile $exp -Top 3 -Table 2>&1
        $LASTEXITCODE | Should Be 0
        (@($t | Where-Object { $_ -match '^#\d+ ' })).Count | Should Be 3
    }

    It 'auto-discovers no export when DataRoot has none and marks interactions unknown' {
        $outAuto = Join-Path $root2 'signals-auto.json'
        $autoArgs = @{ DataRoot = $data2; HistoryDir = 'hist'; FavDir = 'fav'; MasterFile = 'fav.jsonl'; WatchLaterFile = 'wl.jsonl'; Top = 50 }
        & $signals @autoArgs -OutFile $outAuto | Out-Null
        $ea = [System.IO.File]::ReadAllText($outAuto, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
        $ea.summary.interactionSignalsKnown | Should Be $false
        @($ea.missing).Count | Should Be 1
        [int]$ea.summary.videos | Should Be 5
        (@($ea.items | ForEach-Object { $_.bvid }) -join ',') | Should Not Match 'BV1FAVAD0001'
    }

    It 'rejects a malformed export file with exit code 2' {
        $badExp = Join-Path $root2 'bad-export.json'
        [System.IO.File]::WriteAllText($badExp, '{not json', (New-Object System.Text.UTF8Encoding($false)))
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $signals -DataRoot $data2 -HistoryDir 'hist' -FavDir 'fav' -MasterFile 'fav.jsonl' -WatchLaterFile 'wl.jsonl' -ExportFile $badExp | Out-Null
        $LASTEXITCODE | Should Be 2
    }

    It 'refuses an OutFile that is the history file, the export file or the script itself' {
        $hf = Join-Path $hist '2026-12.jsonl'
        $h1 = (Get-FileHash -LiteralPath $hf).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $signals -DataRoot $data -HistoryDir 'hist' -FavDir 'fav' -MasterFile 'fav.jsonl' -WatchLaterFile 'wl.jsonl' -ExportFile $exp -OutFile $hf | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $hf).Hash | Should Be $h1

        $h2 = (Get-FileHash -LiteralPath $exp).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $signals -DataRoot $data -HistoryDir 'hist' -FavDir 'fav' -MasterFile 'fav.jsonl' -WatchLaterFile 'wl.jsonl' -ExportFile $exp -OutFile $exp | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $exp).Hash | Should Be $h2

        $scriptCopy = Join-Path $root2 'signals-copy.ps1'
        Copy-Item -LiteralPath $signals -Destination $scriptCopy -Force
        $h3 = (Get-FileHash -LiteralPath $scriptCopy).Hash
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptCopy -DataRoot $data -HistoryDir 'hist' -FavDir 'fav' -MasterFile 'fav.jsonl' -WatchLaterFile 'wl.jsonl' -ExportFile $exp -OutFile $scriptCopy | Out-Null
        $LASTEXITCODE | Should Be 2
        (Get-FileHash -LiteralPath $scriptCopy).Hash | Should Be $h3
    }
}

Describe 'signals.ps1 temp cleanup' {
    It 'removes the temp fixture directory' {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force }
        Test-Path -LiteralPath $tmp | Should Be $false
    }
}
