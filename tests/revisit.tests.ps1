#requires -version 5.1
<#
  Behaviour tests for lib\revisit.ps1 (pure helpers of T5 delayed revisit):
  directory-name fallback, queue round trip, keyword terms, snapshot diff.
  Pester 3.x; no network. CJK fixtures are built from code points because this
  file is BOM-less and Windows PowerShell 5.1 would decode raw CJK as ANSI.
#>

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'lib\revisit.ps1')

$script:rvTmp = Join-Path ([System.IO.Path]::GetTempPath()) ('revisit-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $script:rvTmp -Force | Out-Null
function Rw-Cjk([int[]]$cp) { return (-join ($cp | ForEach-Object { [string][char]$_ })) }

Describe 'lib\revisit.ps1 directory name and queue' {
    It 'uses Dirs.Revisit when present and otherwise the code-point default' {
        $cfgA = [pscustomobject]@{ Dirs = [pscustomobject]@{ Revisit = 'my-revisit' } }
        (Get-RevisitDirName -Cfg $cfgA) | Should Be 'my-revisit'
        $cfgB = [pscustomobject]@{ Dirs = [pscustomobject]@{ Heat = 'heat' } }
        $def = Rw-Cjk @(0x5ef6, 0x65f6, 0x56de, 0x770b)
        (Get-RevisitDirName -Cfg $cfgB) | Should Be $def
        (Get-RevisitDirName -Cfg $cfgB -Fallback 'fb') | Should Be 'fb'
    }

    It 'round-trips a queue atomically and returns an empty default for a missing file' {
        $qpath = Join-Path $script:rvTmp 'q\queue.json'
        $empty = Get-RevisitQueue -Path $qpath
        @($empty.entries).Count | Should Be 0
        $q = [ordered]@{ schema = 'bili-revisit-queue/0.1'; updatedAt = '2026-12-26T00:00:00+08:00'; entries = @([ordered]@{ id = 'e1'; bvid = 'BV1test'; status = 'pending'; dueAt = '2026-12-27T00:00:00+08:00' }) }
        Save-RevisitQueue -Path $qpath -Queue $q
        $back = Get-RevisitQueue -Path $qpath
        @($back.entries).Count | Should Be 1
        $back.entries[0].id | Should Be 'e1'
        @(Get-ChildItem -LiteralPath (Split-Path -Parent $qpath) -Filter '.revisit-queue-*.tmp' -Force).Count | Should Be 0
        $q.updatedAt = '2026-12-26T00:01:00+08:00'; Save-RevisitQueue -Path $qpath -Queue $q
        (Get-RevisitQueue -Path $qpath).updatedAt | Should Be '2026-12-26T00:01:00+08:00'
    }

    It 'rejects a malformed queue file' {
        $bad = Join-Path $script:rvTmp 'bad.json'
        [System.IO.File]::WriteAllText($bad, '{"schema":"x"}', (New-Object System.Text.UTF8Encoding($false)))
        { Get-RevisitQueue -Path $bad } | Should Throw
    }

    It 'rejects an unsupported schema and a non-array entries shape' {
        # regression (F7): the CLI used to accept any JSON that merely had an
        # 'entries' property, so a wrong-shaped queue could be listed/overwritten.
        $one = Join-Path $script:rvTmp 'wrong-schema.json'
        [System.IO.File]::WriteAllText($one, '{"schema":"bogus/9","entries":[]}', (New-Object System.Text.UTF8Encoding($false)))
        { Get-RevisitQueue -Path $one } | Should Throw 'unsupported or missing schema'
        $two = Join-Path $script:rvTmp 'wrong-entries.json'
        [System.IO.File]::WriteAllText($two, '{"schema":"bili-revisit-queue/0.1","entries":{"id":"e1"}}', (New-Object System.Text.UTF8Encoding($false)))
        { Get-RevisitQueue -Path $two } | Should Throw 'entries must be an array'
        $three = Join-Path $script:rvTmp 'null-entries.json'
        [System.IO.File]::WriteAllText($three, '{"schema":"bili-revisit-queue/0.1","entries":null}', (New-Object System.Text.UTF8Encoding($false)))
        { Get-RevisitQueue -Path $three } | Should Throw 'missing entries array'
    }
}

Describe 'lib\revisit.ps1 keyword terms' {
    $w1 = Rw-Cjk @(0x5927, 0x6c14)
    $w2 = Rw-Cjk @(0x667a, 0x80fd)
    $msgs = @("$w1 $w2 hello", "$w1 kangaroo hello", "$w2 $w1 $w1", '[hello] hello')
    $terms = @(Get-RevisitTopTerms -Messages $msgs -Top 8)
    $map = @{}; foreach ($t in $terms) { $map[$t.term] = $t.count }

    It 'counts CJK bigrams and ASCII words, drops single hits and bracket tokens' {
        $map[$w1] | Should Be 4
        $map[$w2] | Should Be 2
        $map.ContainsKey('kangaroo') | Should Be $false
        # [hello] is stripped as a bracketed token, so only the plain words count: 3
        $map['hello'] | Should Be 3
    }

    It 'sorts by count desc then term and honours -Top' {
        $terms[0].term | Should Be $w1
        @(Get-RevisitTopTerms -Messages $msgs -Top 1).Count | Should Be 1
        @(Get-RevisitTopTerms -Messages $msgs -Top 0).Count | Should Be 0
    }

    It 'strips URLs so protocol, host and path words never become terms' {
        # regression (F2): ASCII words inside https://... used to be counted.
        $urlMsgs = @('https://example.com/video123 https://example.com/video123', 'see https://example.com/video123', 'http://foo.example.org/path?q=video123')
        $ut = @(Get-RevisitTopTerms -Messages $urlMsgs -Top 8)
        $utTerms = @($ut | ForEach-Object { $_.term })
        ($utTerms -contains 'https') | Should Be $false
        ($utTerms -contains 'http') | Should Be $false
        ($utTerms -contains 'example') | Should Be $false
        ($utTerms -contains 'com') | Should Be $false
        ($utTerms -contains 'video123') | Should Be $false
        # 'see' occurs once only and must not appear either; nothing else is left
        $utTerms.Count | Should Be 0
        # URLs next to real words: the real word still counts, URL noise does not
        $mixMsgs = @('alpha https://example.com/video123 alpha', 'alpha https://example.com/video123')
        $mt = @(Get-RevisitTopTerms -Messages $mixMsgs -Top 8)
        (@($mt | ForEach-Object { $_.term }) -join ',') | Should Be 'alpha'
        # alpha appears 3 times (two real words in the first message, one in the second)
        $mt[0].count | Should Be 3
        # review round 2 low risk: upper-case scheme / host must be stripped too
        $upMsgs = @('HTTPS://Example.COM/Video123 HTTPS://Example.COM/Video123', 'prefix HTTPS://Example.COM/Video123')
        $ut2 = @(Get-RevisitTopTerms -Messages $upMsgs -Top 8 | ForEach-Object { $_.term })
        ($ut2 -contains 'https') | Should Be $false
        ($ut2 -contains 'example') | Should Be $false
        ($ut2 -contains 'com') | Should Be $false
        ($ut2 -contains 'video123') | Should Be $false
        # URL followed directly by CJK text: only the URL is removed, the CJK text remains
        $cjkMsgs = @('https://example.com/path好看', 'https://example.com/path好看')
        $ct = @(Get-RevisitTopTerms -Messages $cjkMsgs -Top 8)
        ($ct | ForEach-Object { $_.term }) -join ',' | Should Be '好看'
        $ct[0].count | Should Be 2
    }
}

Describe 'lib\revisit.ps1 snapshot diff' {
    $base = [pscustomobject]@{
        takenAt = '2026-12-20T00:00:00+08:00'; endReached = $true
        comments = @(
            [pscustomobject]@{ rpid = 'r1'; uname = 'u1'; ctime = 100; msg = 'm1'; like = 5; rcount = 0 },
            [pscustomobject]@{ rpid = 'r2'; uname = 'u2'; ctime = 90; msg = 'm2'; like = 9; rcount = 0 },
            [pscustomobject]@{ rpid = 'r3'; uname = 'u3'; ctime = 80; msg = 'm3'; like = 1; rcount = 0 }
        )
        keywords = @([pscustomobject]@{ term = 'old'; count = 3 }, [pscustomobject]@{ term = 'both'; count = 2 })
        stats = [pscustomobject]@{ view = 100; danmaku = 10; fav = 20 }
    }
    $cur = [pscustomobject]@{
        takenAt = '2026-12-27T00:00:00+08:00'; endReached = $false
        comments = @(
            [pscustomobject]@{ rpid = 'r1'; uname = 'u1'; ctime = 100; msg = 'm1'; like = 5; rcount = 0 },
            [pscustomobject]@{ rpid = 'r3'; uname = 'u3'; ctime = 80; msg = 'm3'; like = 1; rcount = 0 },
            [pscustomobject]@{ rpid = 'r4'; uname = 'u4'; ctime = 120; msg = 'm4'; like = 2; rcount = 0 },
            [pscustomobject]@{ rpid = 'r5'; uname = 'u5'; ctime = 110; msg = 'm5'; like = 8; rcount = 0 },
            [pscustomobject]@{ rpid = 'r6'; uname = 'u6'; ctime = 130; msg = 'm6'; like = 8; rcount = 0 }
        )
        keywords = @([pscustomobject]@{ term = 'new'; count = 4 }, [pscustomobject]@{ term = 'both'; count = 5 })
        stats = [pscustomobject]@{ view = 150; danmaku = 7; fav = 25 }
    }
    $d = Compare-RevisitSnapshot -Baseline $base -Current $cur -TopNewCount 5

    It 'counts new comments, window-missing comments and top-5 hot new order' {
        $d.baselineCount | Should Be 3
        $d.currentCount | Should Be 5
        $d.newCount | Should Be 3
        $d.missingFromWindowCount | Should Be 1
        (@($d.topNewComments | ForEach-Object { $_.rpid }) -join ',') | Should Be 'r6,r5,r4'
        @($d.topNewComments).Count | Should Be 3
        $d.topNewComments[0].like | Should Be 8
        $d.baselineAt | Should Be '2026-12-20T00:00:00+08:00'
        $d.currentAt | Should Be '2026-12-27T00:00:00+08:00'
        $two = Compare-RevisitSnapshot -Baseline $base -Current $cur -TopNewCount 2
        @($two.topNewComments).Count | Should Be 2
    }

    It 'computes stats delta and keyword added/removed/movers' {
        $sd = @{}; foreach ($x in $d.statsDelta) { $sd[$x.field] = $x }
        $sd['view'].delta | Should Be 50
        $sd['danmaku'].delta | Should Be -3
        $sd['fav'].delta | Should Be 5
        (@($d.keywords.added | ForEach-Object { $_.term }) -join ',') | Should Be 'new'
        (@($d.keywords.removed | ForEach-Object { $_.term }) -join ',') | Should Be 'old'
        @($d.keywords.movers).Count | Should Be 1
        $d.keywords.movers[0].term | Should Be 'both'
        $d.keywords.movers[0].delta | Should Be 3
    }

    It 'diffs a nested ordered-dictionary snapshot the same as a PSCustomObject one' {
        # regression: the in-memory snapshot passed to Compare is an ordered
        # dictionary; stats/keywords underneath are not PSCustomObjects, so a
        # PSObject.Properties lookup on them silently returned $null.
        $curDict = [ordered]@{
            takenAt = '2026-12-27T00:00:00+08:00'; endReached = $false
            comments = @(
                [ordered]@{ rpid = 'r1'; uname = 'u1'; ctime = 100; msg = 'm1'; like = 5; rcount = 0 },
                [ordered]@{ rpid = 'r3'; uname = 'u3'; ctime = 80; msg = 'm3'; like = 1; rcount = 0 },
                [ordered]@{ rpid = 'r4'; uname = 'u4'; ctime = 120; msg = 'm4'; like = 2; rcount = 0 },
                [ordered]@{ rpid = 'r5'; uname = 'u5'; ctime = 110; msg = 'm5'; like = 8; rcount = 0 },
                [ordered]@{ rpid = 'r6'; uname = 'u6'; ctime = 130; msg = 'm6'; like = 8; rcount = 0 }
            )
            keywords = @([ordered]@{ term = 'new'; count = 4 }, [ordered]@{ term = 'both'; count = 5 })
            stats = [ordered]@{ view = 150; danmaku = 7; fav = 25; source = 'view' }
        }
        $d2 = Compare-RevisitSnapshot -Baseline $base -Current $curDict -TopNewCount 5
        $sd = @{}; foreach ($x in $d2.statsDelta) { $sd[$x.field] = $x }
        $sd['view'].before | Should Be 100
        $sd['view'].after | Should Be 150
        $sd['view'].delta | Should Be 50
        $sd['danmaku'].delta | Should Be -3
        $sd['fav'].delta | Should Be 5
        $d2.newCount | Should Be 3
        $d2.keywords.movers[0].delta | Should Be 3
        (@($d2.topNewComments | ForEach-Object { $_.rpid }) -join ',') | Should Be 'r6,r5,r4'
    }

    It 'flags a partial window and carries the non-full-site note' {
        $d.partialWindow | Should Be $true
        $d.note | Should Match 'not the full site'
        $bothFull = Compare-RevisitSnapshot -Baseline $base -Current ([pscustomobject]@{ takenAt = 'x'; endReached = $true; comments = @(); keywords = @(); stats = [pscustomobject]@{ view = $null; danmaku = $null; fav = $null } })
        $bothFull.partialWindow | Should Be $false
        $sd2 = @{}; foreach ($x in $bothFull.statsDelta) { $sd2[$x.field] = $x }
        $sd2['view'].delta | Should Be $null
    }
}

function New-RvEntryFixture([hashtable]$sets = @{}) {
    $h = [ordered]@{
        id = 'e1'; bvid = 'BV1TEST'; aid = '1'; title = 't'; note = ''
        markedAt = '2026-12-20T00:00:00+08:00'; dueAt = '2026-12-27T00:00:00+08:00'; delaySeconds = 604800; delayDays = 7
        status = 'pending'; attempts = 0; lastAttemptAt = $null; lastError = $null
        baseline = [ordered]@{ ok = $true; at = '2026-12-20T00:00:00+08:00'; snapshotId = 's0'; file = 'BV1TEST\s0.json'; commentCount = 1; endReached = $true; error = $null }
        latest = $null
    }
    foreach ($k in $sets.Keys) { $h[$k] = $sets[$k] }
    return ($h | ConvertTo-Json -Depth 8 | ConvertFrom-Json)
}

Describe 'lib\revisit.ps1 due ordering (pure)' {
    It 'orders pending due entries by parsed instant then id, skipping done, future and invalid' {
        $mk = { param($id, $due, $st) [pscustomobject]@{ id = $id; status = $st; dueAt = $due } }
        $arr = @(
            (& $mk 'a' '2026-12-26T16:00:00Z' 'pending'),      # idx0 = 00:00+08 tie, id a
            (& $mk 'b' '2026-12-27T00:00:00+08:00' 'pending'), # idx1 = same instant, id b
            (& $mk 'c' '2026-12-26T23:59:59+08:00' 'pending'), # idx2 = earliest instant
            (& $mk 'd' '2026-12-20T00:00:00+08:00' 'done'),    # idx3 not pending
            (& $mk 'e' '2026-12-27T00:00:01+08:00' 'pending'), # idx4 one second in the future
            (& $mk 'f' 'not-a-date' 'pending')                 # idx5 invalid timestamp
        )
        $now = [DateTimeOffset]::Parse('2026-12-27T00:00:00+08:00', [System.Globalization.CultureInfo]::InvariantCulture)
        $order = @(Get-RevisitDueOrder -Entries $arr -NowDto $now)
        ($order -join ',') | Should Be '2,0,1'
    }
}

Describe 'lib\revisit.ps1 due entry processing with injected IO' {
    $nowRv = [DateTimeOffset]::Parse('2026-12-27T00:00:00+08:00', [System.Globalization.CultureInfo]::InvariantCulture)
    $fakeBase = [pscustomobject]@{ takenAt = '2026-12-20T00:00:00+08:00'; endReached = $true; comments = @([pscustomobject]@{ rpid = 'r1'; uname = 'u1'; ctime = 1; msg = 'm1'; like = 1; rcount = 0 }); keywords = @(); stats = [pscustomobject]@{ view = 100; danmaku = 5; fav = 20 } }
    $fakeSnap = [pscustomobject]@{ snapshotId = 's1'; commentCount = 2; endReached = $true; takenAt = '2026-12-27T00:00:00+08:00'; comments = @([pscustomobject]@{ rpid = 'r1'; uname = 'u1'; ctime = 1; msg = 'm1'; like = 1; rcount = 0 }, [pscustomobject]@{ rpid = 'r2'; uname = 'u2'; ctime = 2; msg = 'm2'; like = 3; rcount = 0 }); keywords = @(); stats = [pscustomobject]@{ view = 110; danmaku = 6; fav = 21 } }
    $okFetch = { param($b, $p) $fakeSnap }
    $okSave = { param($b, $s) 'BV1TEST\s1.json' }
    $okRead = { param($rel) $fakeBase }

    It 'marks done only after the snapshot is saved and a diff was computed' {
        $e = New-RvEntryFixture
        $r = Invoke-RevisitDueEntry -Entry $e -NowDto $nowRv -Pages 2 -Fetch $okFetch -Save $okSave -ReadBaseline $okRead
        $r.ok | Should Be $true
        $r.status | Should Be 'done'
        $e.status | Should Be 'done'
        $e.attempts | Should Be 1
        $e.lastAttemptAt | Should Be '2026-12-27T00:00:00+08:00'
        $e.latest.ok | Should Be $true
        $e.latest.file | Should Be 'BV1TEST\s1.json'
        $e.latest.diff.newCount | Should Be 1
        $r.item.ok | Should Be $true
        $r.item.newCount | Should Be 1
        $r.item.snapshotId | Should Be 's1'
    }

    It 'keeps the entry pending for retry when saving the snapshot fails after a successful fetch (F1)' {
        # regression: $snap stayed non-null after Save threw, so the entry was
        # reported done with latest.ok=true/file=null even though no evidence
        # file existed on disk.
        $e = New-RvEntryFixture
        $f = { param($b, $p) $fakeSnap }
        $badSave = { param($b, $s) throw 'disk full' }
        $r = Invoke-RevisitDueEntry -Entry $e -NowDto $nowRv -Pages 2 -Fetch $f -Save $badSave -ReadBaseline $okRead
        $r.ok | Should Be $false
        $r.status | Should Be 'pending'
        $r.item.ok | Should Be $false
        $r.item.error | Should Match 'snapshot capture or save failed: disk full'
        $e.status | Should Be 'pending'
        $e.attempts | Should Be 1
        $e.lastAttemptAt | Should Be '2026-12-27T00:00:00+08:00'
        $e.lastError | Should Match 'disk full'
        $e.latest | Should Be $null
    }

    It 'treats a save that returns no path as a failure, not a success' {
        $e = New-RvEntryFixture
        $noPath = { param($b, $s) $null }
        $r = Invoke-RevisitDueEntry -Entry $e -NowDto $nowRv -Pages 2 -Fetch { param($b, $p) $fakeSnap } -Save $noPath -ReadBaseline $okRead
        $r.ok | Should Be $false
        $e.status | Should Be 'pending'
        $e.latest | Should Be $null
        $e.lastError | Should Match 'snapshot save returned no path'
    }

    It 'keeps pending on fetch failure and never calls the save hook' {
        $e = New-RvEntryFixture
        $script:rvSaveCalls = 0
        $badFetch = { param($b, $p) throw 'network down' }
        $countingSave = { param($b, $s) $script:rvSaveCalls++; 'BV1TEST\s1.json' }
        $r = Invoke-RevisitDueEntry -Entry $e -NowDto $nowRv -Pages 2 -Fetch $badFetch -Save $countingSave -ReadBaseline $okRead
        $r.ok | Should Be $false
        $r.status | Should Be 'pending'
        $e.status | Should Be 'pending'
        $e.attempts | Should Be 1
        $e.lastError | Should Match 'snapshot capture or save failed: network down'
        $e.latest | Should Be $null
        $script:rvSaveCalls | Should Be 0
    }

    It 'marks failed without fetching when the baseline is unusable' {
        $e = New-RvEntryFixture @{ baseline = [ordered]@{ ok = $false; at = '2026-12-20T00:00:00+08:00'; snapshotId = $null; file = $null; commentCount = $null; endReached = $null; error = 'nav failed' } }
        $script:rvFetchCalls = 0
        $countingFetch = { param($b, $p) $script:rvFetchCalls++; $fakeSnap }
        $r = Invoke-RevisitDueEntry -Entry $e -NowDto $nowRv -Pages 2 -Fetch $countingFetch -Save $okSave -ReadBaseline $okRead
        $r.ok | Should Be $false
        $r.status | Should Be 'failed'
        $e.status | Should Be 'failed'
        $e.lastError | Should Match 'baseline snapshot unavailable'
        $e.attempts | Should Be 1
        $r.item.baselineOk | Should Be $false
        $script:rvFetchCalls | Should Be 0
    }

    It 'marks failed but keeps the saved snapshot as evidence when the baseline diff fails' {
        $e = New-RvEntryFixture
        $badRead = { param($rel) throw ('baseline snapshot file missing: ' + $rel) }
        $r = Invoke-RevisitDueEntry -Entry $e -NowDto $nowRv -Pages 2 -Fetch $okFetch -Save $okSave -ReadBaseline $badRead
        $r.ok | Should Be $false
        $r.status | Should Be 'failed'
        $e.status | Should Be 'failed'
        $e.attempts | Should Be 1
        $e.latest.ok | Should Be $false
        $e.latest.diff | Should Be $null
        $e.latest.file | Should Be 'BV1TEST\s1.json'
        $e.latest.diffError | Should Match 'baseline snapshot file missing: BV1TEST\\s0.json'
        $e.lastError | Should Match 'baseline read/diff failed'
        $r.item.ok | Should Be $false
        $r.item.snapshotId | Should Be 's1'
    }
}

Describe 'lib\revisit.ps1 cleanup' {
    It 'removes the temporary fixture root' {
        Remove-Item -LiteralPath $script:rvTmp -Recurse -Force -ErrorAction SilentlyContinue
        (Test-Path -LiteralPath $script:rvTmp) | Should Be $false
    }
}
