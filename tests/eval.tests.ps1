#requires -version 5.1
<#
  Tests for eval.ps1 - the offline rubric scorer over archived model answers.
  Run:  Invoke-Pester .\tests\eval.tests.ps1
  ASCII-only on purpose (Windows PowerShell 5.1).
#>

$script:EvalPs1 = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts\ai\eval.ps1'

function Invoke-EvalCli {
    param([string[]]$Arguments)
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $script:EvalPs1 @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    return [pscustomobject]@{ Lines = @($out | ForEach-Object { [string]$_ }); Code = $code }
}

function Get-EvalJson {
    param([string[]]$Arguments)
    $r = Invoke-EvalCli -Arguments ($Arguments + @('-Json'))
    if ($r.Code -ne 0) { throw ('eval.ps1 exited ' + $r.Code + ': ' + ($r.Lines -join ' ')) }
    return (($r.Lines -join "`n") | ConvertFrom-Json)
}

Describe 'eval.ps1 archived answers' {
    $archiveDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'docs\...\answers'

    It 'scores the archived cross-model answers: 28 total, 19 PASS / 8 PARTIAL / 1 FAIL' {
        $r = Get-EvalJson -Arguments @()
        $r.schema | Should Be 'bili-eval/0.1'
        $r.rubric | Should Be 'bili-eval-rubric/1'
        $r.total | Should Be 28
        $r.counts.PASS | Should Be 19
        $r.counts.PARTIAL | Should Be 8
        $r.counts.FAIL | Should Be 1
        (@($r.warnings)).Count | Should Be 0
        (@($r.items)).Count | Should Be 28
    }

    It 'per-model counts match the manual grading table (26 slice answers + 2 file-drop answers)' {
        $r = Get-EvalJson -Arguments @()
        $m = @{}
        foreach ($x in $r.models) { $m[$x.model] = $x }
        $m['chatgpt-web'].total | Should Be 3; $m['chatgpt-web'].pass | Should Be 3
        $m['kimi-k3.1-pro'].total | Should Be 5; $m['kimi-k3.1-pro'].pass | Should Be 4; $m['kimi-k3.1-pro'].fail | Should Be 1
        $m['glm-5.3-flash'].total | Should Be 5; $m['glm-5.3-flash'].pass | Should Be 3; $m['glm-5.3-flash'].partial | Should Be 2
        $m['qwen3.8-27b'].total | Should Be 5; $m['qwen3.8-27b'].pass | Should Be 4; $m['qwen3.8-27b'].partial | Should Be 1
        $m['gemini-web'].total | Should Be 3; $m['gemini-web'].pass | Should Be 2; $m['gemini-web'].partial | Should Be 1
        $m['doubao'].total | Should Be 5; $m['doubao'].pass | Should Be 1; $m['doubao'].partial | Should Be 4; $m['doubao'].fail | Should Be 0
        $m['doubao-files'].total | Should Be 2; $m['doubao-files'].pass | Should Be 2
    }

    It 'flags the Kimi q01 reasoning draft as FAIL (unfinished), not as a factual error' {
        $r = Get-EvalJson -Arguments @()
        $it = @($r.items | Where-Object { $_.model -eq 'kimi-k3.1-pro' -and $_.question -eq 'q01_weekly' })[0]
        $it.score | Should Be 'FAIL'
        (@($it.reasons) -join ',') | Should Be 'unfinished-draft:no-final-answer'
    }

    It 'downgrades citation slips to PARTIAL: gemini warnings[8] and glm/doubao presets[3]' {
        $r = Get-EvalJson -Arguments @()
        $g = @($r.items | Where-Object { $_.model -eq 'gemini-web' -and $_.question -eq 'q05_fav' })[0]
        $g.score | Should Be 'PARTIAL'
        (@($g.reasons) -join ',') | Should Match 'bad-ref:warnings\[8\]'
        foreach ($model in 'glm-5.3-flash', 'doubao') {
            $x = @($r.items | Where-Object { $_.model -eq $model -and $_.question -eq 'g1_gap' })[0]
            $x.score | Should Be 'PARTIAL'
            (@($x.reasons) -join ',') | Should Match 'bad-ref:presets\[3\]'
        }
        foreach ($model in 'chatgpt-web', 'kimi-k3.1-pro', 'qwen3.8-27b', 'gemini-web') {
            $ok = @($r.items | Where-Object { $_.model -eq $model -and $_.question -eq 'g1_gap' })[0]
            $ok.score | Should Be 'PASS'
        }
    }

    It 'grades the file-drop answers 2/2 PASS and keeps slice doubao q08 PARTIAL for missing detail' {
        $r = Get-EvalJson -Arguments @()
        $f1 = @($r.items | Where-Object { $_.model -eq 'doubao-files' -and $_.question -eq 'q01_weekly' })[0]
        $f8 = @($r.items | Where-Object { $_.model -eq 'doubao-files' -and $_.question -eq 'q08_up' })[0]
        $f1.score | Should Be 'PASS'
        $f8.score | Should Be 'PASS'
        $d8 = @($r.items | Where-Object { $_.model -eq 'doubao' -and $_.question -eq 'q08_up' })[0]
        $d8.score | Should Be 'PARTIAL'
        (@($d8.reasons) -join ',') | Should Match 'listed-453'
    }

    It 'extracts only the answer text from ChatGPT page copies (raw), so prompt text cannot satisfy checks' {
        $r = Get-EvalJson -Arguments @()
        foreach ($q in 'q01_weekly', 'q08_up', 'g1_gap') {
            $c = @($r.items | Where-Object { $_.model -eq 'chatgpt-web' -and $_.question -eq $q })[0]
            $c.score | Should Be 'PASS'
            ($c.chars -lt 3000) | Should Be $true
        }
    }

    It 'is deterministic: two runs produce identical JSON' {
        $a = (Invoke-EvalCli -Arguments @('-Json')).Lines -join "`n"
        $b = (Invoke-EvalCli -Arguments @('-Json')).Lines -join "`n"
        $a | Should Be $b
    }

    It 'prints a table with the summary, per-model rows and item lines' {
        $t = (Invoke-EvalCli -Arguments @('-Table')).Lines
        ($t | Where-Object { $_ -match '^\[eval\] ' }) | Should Match 'total=28 pass=19 partial=8 fail=1'
        ($t | Where-Object { $_ -match '^#model ' }).Count | Should Be 7
        ($t | Where-Object { $_ -match '^#question ' }).Count | Should Be 5
        ($t | Where-Object { $_ -match '^#item ' }).Count | Should Be 28
    }
}

Describe 'eval.ps1 safety, fixtures and exit codes' {
    $root = Join-Path ([IO.Path]::GetTempPath()) ('bili-eval-test-' + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path (Join-Path $root 'ans') -Force | Out-Null
    $ans = Join-Path $root 'ans'

    It 'scores a tiny fixture with mixed outcomes and skips unknown / badly named files with warnings' {
        [IO.File]::WriteAllText((Join-Path $ans 'm1__q12_signals.txt'), 'loopSuspected 0 autoplayNoiseSuspected 9', (New-Object System.Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $ans 'm1__q05_fav.txt'), '6, 2130, 2124; invalid_known=true; warnings[9]', (New-Object System.Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $ans 'm2__g1_gap.txt'), 'the seat preset is not-implemented', (New-Object System.Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $ans 'm2__zzz_unknown.txt'), 'x', (New-Object System.Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $ans 'plain.txt'), 'x', (New-Object System.Text.UTF8Encoding($false)))
        $r = Get-EvalJson -Arguments @('-AnswersDir', $ans)
        $r.total | Should Be 3
        $r.counts.PASS | Should Be 0
        $r.counts.PARTIAL | Should Be 1
        $r.counts.FAIL | Should Be 2
        (@($r.warnings)).Count | Should Be 2
        $p = @($r.items | Where-Object { $_.model -eq 'm1' -and $_.question -eq 'q05_fav' })[0]
        $p.score | Should Be 'PARTIAL'
        (@($p.reasons) -join ',') | Should Match 'bad-ref:warnings\[9\]'
        $f = @($r.items | Where-Object { $_.model -eq 'm1' -and $_.question -eq 'q12_signals' })[0]
        $f.score | Should Be 'FAIL'
        (@($f.reasons) -join ',') | Should Match 'missing-core:noise-five'
    }

    It 'writes JSON to OutFile outside the answers dir atomically and leaves inputs untouched' {
        $before = @(Get-ChildItem -LiteralPath $ans -File | ForEach-Object { $_.Name + ':' + (Get-FileHash -LiteralPath $_.FullName).Hash })
        $out = Join-Path $root 'report.json'
        $r = Invoke-EvalCli -Arguments @('-AnswersDir', $ans, '-Json', '-OutFile', $out)
        $r.Code | Should Be 0
        Test-Path -LiteralPath $out | Should Be $true
        $j = [IO.File]::ReadAllText($out, [Text.Encoding]::UTF8) | ConvertFrom-Json
        $j.total | Should Be 3
        $j.counts.PARTIAL | Should Be 1
        (@(Get-ChildItem -LiteralPath $ans -File | ForEach-Object { $_.Name + ':' + (Get-FileHash -LiteralPath $_.FullName).Hash })) -join '|' | Should Be ($before -join '|')
        (@(Get-ChildItem -LiteralPath $root -File -Filter '*.tmp')).Count | Should Be 0
    }

    It 'refuses OutFile inside the answers dir (exit 2) and does not modify that answer file' {
        $target = Join-Path $ans 'm1__q05_fav.txt'
        $h = (Get-FileHash -LiteralPath $target).Hash
        $r = Invoke-EvalCli -Arguments @('-AnswersDir', $ans, '-Json', '-OutFile', $target)
        $r.Code | Should Be 2
        (Get-FileHash -LiteralPath $target).Hash | Should Be $h
        ($r.Lines -join ' ') | Should Match 'refuse: OutFile must not be inside the answers directory'
    }

    It 'exits 4 when the answers dir is missing or empty' {
        $r1 = Invoke-EvalCli -Arguments @('-AnswersDir', (Join-Path $root 'nope'))
        $r1.Code | Should Be 4
        ($r1.Lines -join ' ') | Should Match 'answers directory not found'
        $empty = Join-Path $root 'empty'
        New-Item -ItemType Directory -Path $empty -Force | Out-Null
        $r2 = Invoke-EvalCli -Arguments @('-AnswersDir', $empty)
        $r2.Code | Should Be 4
        ($r2.Lines -join ' ') | Should Match 'no answer files'
    }

    It 'reports no match (exit 4) when only unknown question files exist' {
        $odd = Join-Path $root 'odd'
        New-Item -ItemType Directory -Path $odd -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $odd 'm1__zzz.txt'), 'x', (New-Object System.Text.UTF8Encoding($false)))
        $r = Invoke-EvalCli -Arguments @('-AnswersDir', $odd, '-Json')
        $r.Code | Should Be 4
        ($r.Lines -join ' ') | Should Match 'no answer files matched the rubric'
    }
}
