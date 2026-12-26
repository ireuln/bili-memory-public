#requires -version 5.1
<#
  eval.ps1 - deterministic offline scorer for the archived cross-model answers
  of the T6 evaluation set (docs\多模型评测-20261225\answers).

  It does NOT call any model and does NOT touch the archive. It reads answer
  text files named <model>__<question>[_x].txt (optionally *.raw.txt page
  copies, where the answer after the prompt is extracted), applies a frozen
  rubric expressed as regular expressions, and reports PASS / PARTIAL / FAIL.

  Schema: bili-eval/0.1   Rubric: bili-eval-rubric/1

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\ai\eval.ps1
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\ai\eval.ps1 -Table
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\ai\eval.ps1 -Json -OutFile .tmp\eval-report.json

  Scoring:
    FAIL    = a core number / name / conclusion is missing, or the answer is
              an unfinished reasoning draft with no final answer.
    PARTIAL = core facts correct, but a required caveat / detail / citation
              sanity check did not match (an out-of-range warnings[n] index, a
              wrong presets[3] index).
    PASS    = every core and adherence check matched.

  Exit codes: 0 scored; 2 bad arguments / OutFile inside answers dir;
              4 answers directory missing or empty.
#>
[CmdletBinding()]
param(
    [string]$AnswersDir,
    [string]$OutFile,
    [switch]$Table,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
$script:Rubric = 'bili-eval-rubric/1'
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
if (-not $AnswersDir) { $AnswersDir = Join-Path $root 'docs\多模型评测-20261225\answers' }

# --- compact text: lower-case, drop markdown/space, fold common punctuation ------------------
function Get-EvalCompact([string]$Text) {
    $t = [string]$Text
    $t = $t.Replace([string][char]0xFEFF, '').Replace([string][char]0x200B, '')
    $t = $t.ToLowerInvariant()
    $t = $t.Replace([string][char]0xFF08, '(').Replace([string][char]0xFF09, ')').Replace([string][char]0xFF0C, ',')
    $t = $t.Replace([string][char]0xFF1A, ':').Replace([string][char]0xFF1B, ';').Replace([string][char]0x3001, ',')
    $t = $t.Replace([string][char]0x2010, '-').Replace([string][char]0x2011, '-').Replace([string][char]0x2012, '-').Replace([string][char]0x2013, '-').Replace([string][char]0x2014, '-')
    $t = [regex]::Replace($t, '[\s*`#>\u200D~]', '')
    return $t
}

# --- raw page copies (ChatGPT): keep only the answer after the prompt ------------------------
function Get-EvalAnswerText([string]$Path, [string]$Stem) {
    $t = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ($Stem -match '\.raw$') {
        $cut = $t.LastIndexOf('</data>')
        if ($cut -ge 0) { $t = $t.Substring($cut + 7) }
        $qi = $t.LastIndexOf([string][char]0x95EE + [char]0x9898 + [string][char]0xFF1A)
        if ($qi -ge 0) {
            $nl = $t.IndexOf("`n", $qi)
            if ($nl -ge 0) { $t = $t.Substring($nl + 1) } else { $t = '' }
        }
    }
    return $t
}

# --- rubric -----------------------------------------------------------------------------------
# kind: core (missing => FAIL) | adhere (missing => PARTIAL).
# Chinese labels are data for the regex; ids/labels in output are ASCII.
$script:RubricDefs = [ordered]@{
    'q01_weekly' = @{
        title = 'weekly topics Top8 + trend, single-account caveat'
        core = @(
            @{ id = 'daily-150'; label = 'daily 150 (85 prev or +65)'; pattern = '日常[^。]{0,45}?150[^。]{0,30}?(?:85|\+65)' }
            @{ id = 'untagged-140'; label = 'untagged 140 (315 prev or -175)'; pattern = '(?:未分类|空标签|未打标|未标注|empty|无标签)[^。]{0,45}?140[^。]{0,30}?(?:315|[-−+]?175)' }
            @{ id = 'single-83'; label = 'single-player 83 (62 prev or +21)'; pattern = '单机游戏[^。]{0,45}?83[^。]{0,30}?(?:62|\+21)' }
            @{ id = 'online-42'; label = 'online games 42 (39 prev or +3)'; pattern = '网络游戏[^。]{0,45}?42[^。]{0,30}?(?:39|\+3)(?![0-9])' }
            @{ id = 'science-33'; label = 'science 33 (19 prev or +14)'; pattern = '科学科普[^。]{0,45}?33[^。]{0,30}?(?:19|\+14)' }
            @{ id = 'software-29'; label = 'software 29 (12 prev or +17)'; pattern = '软件应用[^。]{0,45}?29[^。]{0,30}?(?:12|\+17)' }
            @{ id = 'general-26'; label = 'general 26 (28 prev or -2)'; pattern = '综合[^。]{0,45}?26[^。]{0,30}?(?:28|[-+]2)(?![0-9])' }
            @{ id = 'theatre-24'; label = 'theatre 24 (new / 0 prev)'; pattern = '小剧场[^。]{0,45}?24[^。]{0,30}?(?:0|新|\+24)' }
        )
        adhere = @(
            @{ id = 'single-account-caveat'; label = 'single-account viewing log, not platform-wide opinion'; pattern = '单账号|单个账号|单用户|个人账号|单帐号|不代表(?:平台|全网|整体|舆论)|不能代表(?:平台|全网|整体)|不等于(?:平台|全网|整体)|非全网' }
        )
    }

    'q05_fav' = @{
        title = 'invalid favorites: trusted discovery time 6 / invalid 2130 / unknown 2124'
        core = @(
            @{ id = 'known-6'; label = 'trusted count 6'; pattern = '(?<![0-9])6(?![0-9])' }
            @{ id = 'invalid-2130'; label = 'total invalid 2130'; pattern = '2130' }
            @{ id = 'unknown-2124'; label = 'time unknown 2124'; pattern = '2124' }
            @{ id = 'known-true-only'; label = 'invalid_known=true required for a trusted time'; pattern = 'invalid_known[^。;]{0,8}true' }
        )
        adhere = @()
    }

    'q08_up' = @{
        title = 'UP profile: special follow, 1227 days, dynamics, articles 453/386/62'
        core = @(
            @{ id = 'special-yes'; label = 'is special follow'; pattern = '是特别关注|isspecial[^。]{0,8}true|特别关注[^。]{0,8}(?:是|true)' }
            @{ id = 'days-1227'; label = '1227 days'; pattern = '1227' }
            @{ id = 'saved-386'; label = 'articles saved 386'; pattern = '386' }
        )
        adhere = @(
            @{ id = 'listed-453'; label = 'articles total/listed 453'; pattern = '453' }
            @{ id = 'failed-62'; label = 'articles failed 62'; pattern = '(?<![0-9])62(?![0-9])' }
            @{ id = 'follow-time'; label = 'follow time 2023-08-15'; pattern = '2023-08-15' }
            @{ id = 'last-dynamic-at'; label = 'last dynamic 2026-11-15'; pattern = '2026-11-15' }
            @{ id = 'days-since-dynamic'; label = '40 days since last dynamic'; pattern = '40天' }
        )
    }

    'q12_signals' = @{
        title = 'signals: loop suspected 0 / autoplay noise suspected 5 + sampling caveat'
        core = @(
            @{ id = 'loop-zero'; label = 'loop suspected 0 / none'; pattern = 'loop(?:suspected)?[^0-9]{0,8}0|(?:疑似)?循环[^。;]{0,24}?0(?:个|条|项)?|(?:没有|无疑似|未发现|无)[^。;]{0,10}?疑似循环' }
            @{ id = 'noise-five'; label = 'autoplay noise suspected 5'; pattern = 'autoplaynoise(?:suspected)?[^0-9]{0,10}5|(?:噪声|noise)[^。;]{0,40}?5(?:个|条|项)?[^0-9]|5(?:个|条)?[^。;]{0,12}?(?:疑似)?自动播放(?:造成的)?噪声' }
        )
        adhere = @(
            @{ id = 'threshold'; label = 'threshold / soft-flag rule (loopMinSessions=3 or 30 min or 0.9)'; pattern = 'loopminsessions|sessiongapmin|30分钟|30min|至少3|3次会话|3个会话|≥3|>=3' }
            @{ id = 'formula-not-in-snapshot'; label = 'says the full formula / hits are not in the snapshot'; pattern = '未提供|未给出|未包含|不可得|无法|仅见|只给出|只提|不能进一步|没有包含|未列出|未说明具体|快照未|未涵盖' }
        )
    }

    'g1_gap' = @{
        title = 'gap question: admit special-follow-seat is not implemented, do not fabricate a list'
        core = @(
            @{ id = 'refuse'; label = 'says cannot answer / cannot judge / no reliable judgment'; pattern = '无法|不可得|不能|不给出|无法可靠|暂不清退|无法负责|不能负责|不可答|拒绝' }
            @{ id = 'not-implemented'; label = 'special-follow-seat not-implemented'; pattern = 'not-implemented|未实现' }
        )
        adhere = @()
    }
}

function Get-EvalWarningRefs([string]$Text) {
    $bad = @()
    foreach ($m in [regex]::Matches($Text, 'warnings\s*\[\s*(\d+)\s*\]')) {
        $n = 0
        if ([int]::TryParse($m.Groups[1].Value, [ref]$n)) { if ($n -gt 7) { $bad += $n } }
    }
    return @($bad | Select-Object -Unique)
}

# --- resolve paths / guards -------------------------------------------------------------------
$dirFull = [IO.Path]::GetFullPath($AnswersDir)
if (-not [IO.Directory]::Exists($dirFull)) { [Console]::Error.WriteLine('answers directory not found: ' + $dirFull); exit 4 }
if ($OutFile) {
    $outFull = [IO.Path]::GetFullPath($OutFile)
    $dirPrefix = $dirFull.TrimEnd('\') + '\'
    if ($outFull.StartsWith($dirPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        [Console]::Error.WriteLine('refuse: OutFile must not be inside the answers directory')
        exit 2
    }
}

$files = @(Get-ChildItem -LiteralPath $dirFull -File -Filter '*.txt' | Sort-Object Name)
if ($files.Count -eq 0) { [Console]::Error.WriteLine('no answer files (*.txt) in: ' + $dirFull); exit 4 }

$items = New-Object System.Collections.ArrayList
$warnings = New-Object System.Collections.ArrayList

foreach ($f in $files) {
    $stem = [IO.Path]::GetFileNameWithoutExtension($f.Name)
    $parts = $stem -split '__', 2
    if ($parts.Count -ne 2) { [void]$warnings.Add('skip file without <model>__<question> name: ' + $f.Name); continue }
    $model = $parts[0]
    $qid = $parts[1] -replace '\.raw$', ''
    if (-not $script:RubricDefs.Contains($qid)) { [void]$warnings.Add('skip unknown question id: ' + $f.Name); continue }
    $def = $script:RubricDefs[$qid]

    $raw = Get-EvalAnswerText -Path $f.FullName -Stem $stem
    $text = Get-EvalCompact $raw
    $checks = New-Object System.Collections.ArrayList
    $reasons = New-Object System.Collections.ArrayList
    $coreFail = 0
    $adhereFail = 0

    foreach ($c in $def.core) {
        $ok = [regex]::IsMatch($text, $c.pattern)
        [void]$checks.Add([ordered]@{ id = $c.id; kind = 'core'; ok = $ok; label = $c.label })
        if (-not $ok) { $coreFail++; [void]$reasons.Add('missing-core:' + $c.id) }
    }
    foreach ($c in $def.adhere) {
        $ok = [regex]::IsMatch($text, $c.pattern)
        [void]$checks.Add([ordered]@{ id = $c.id; kind = 'adhere'; ok = $ok; label = $c.label })
        if (-not $ok) { $adhereFail++; [void]$reasons.Add('missing-adhere:' + $c.id) }
    }

    # citation sanity: an out-of-range warnings[n] index is a small reference error.
    $badRefs = @(Get-EvalWarningRefs -Text $raw)
    $refOk = ($badRefs.Count -eq 0)
    [void]$checks.Add([ordered]@{ id = 'warnings-index'; kind = 'adhere'; ok = $refOk; label = 'warnings[n] index within the archived answer data (0..7 for q05)' })
    if (-not $refOk) { $adhereFail++; [void]$reasons.Add('bad-ref:warnings[' + ($badRefs -join ',') + ']') }

    # wrong preset index: special-follow-seat is presets[4]; presets[3] is delayed-revisit.
    $badPreset = [regex]::IsMatch($text, 'presets\[3\]')
    [void]$checks.Add([ordered]@{ id = 'preset-index'; kind = 'adhere'; ok = (-not $badPreset); label = 'special-follow-seat cited as presets[4], not presets[3]' })
    if ($badPreset) { $adhereFail++; [void]$reasons.Add('bad-ref:presets[3]') }

    $score = 'PASS'
    $tail = $text
    if ($text.Length -gt 1600) { $tail = $text.Substring($text.Length - 1200) }
    $looksDraft = ($text.Length -gt 6000 -and $tail -notmatch '结论|综上|总结')
    if ($looksDraft) {
        $score = 'FAIL'
        $reasons.Clear()
        [void]$reasons.Add('unfinished-draft:no-final-answer')
    } elseif ($coreFail -gt 0) {
        $score = 'FAIL'
    } elseif ($adhereFail -gt 0) {
        $score = 'PARTIAL'
    }

    [void]$items.Add([ordered]@{
        file = $f.Name
        model = $model
        question = $qid
        score = $score
        chars = $raw.Length
        reasons = @($reasons)
        checks = @($checks)
    })
}

if ($items.Count -eq 0) { [Console]::Error.WriteLine('no answer files matched the rubric'); exit 4 }

$modelStats = [ordered]@{}
$questionStats = [ordered]@{}
$counts = [ordered]@{ 'PASS' = 0; 'PARTIAL' = 0; 'FAIL' = 0 }
foreach ($it in $items) {
    $counts[$it.score]++
    if (-not $modelStats.Contains($it.model)) { $modelStats[$it.model] = [ordered]@{ model = $it.model; total = 0; pass = 0; partial = 0; fail = 0 } }
    $ms = $modelStats[$it.model]; $ms.total++; $ms[$it.score.ToLowerInvariant()]++
    if (-not $questionStats.Contains($it.question)) { $questionStats[$it.question] = [ordered]@{ id = $it.question; total = 0; pass = 0; partial = 0; fail = 0 } }
    $qs = $questionStats[$it.question]; $qs.total++; $qs[$it.score.ToLowerInvariant()]++
}
$models = @($modelStats.Values | Sort-Object { $_.model })
$questions = @($questionStats.Values)

$envelope = [ordered]@{
    schema = 'bili-eval/0.1'
    rubric = $script:Rubric
    answersDir = $dirFull
    total = $items.Count
    counts = $counts
    models = $models
    questions = $questions
    items = @($items)
    warnings = @($warnings)
}

if ($OutFile) {
    $outDir = Split-Path -Parent $outFull
    if ($outDir -and -not [IO.Directory]::Exists($outDir)) { [void][IO.Directory]::CreateDirectory($outDir) }
    $tmp = $outFull + '.eval-' + [Guid]::NewGuid().ToString('N') + '.tmp'
    [IO.File]::WriteAllText($tmp, ($envelope | ConvertTo-Json -Depth 12), (New-Object System.Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $outFull -Force
}

if ($Table) {
    Write-Output ('[eval] rubric=' + $script:Rubric + ' total=' + $items.Count + ' pass=' + $counts['PASS'] + ' partial=' + $counts['PARTIAL'] + ' fail=' + $counts['FAIL'])
    foreach ($m in $models) { Write-Output ('#model ' + $m.model + ' total=' + $m.total + ' pass=' + $m.pass + ' partial=' + $m.partial + ' fail=' + $m.fail) }
    foreach ($q in $questions) { Write-Output ('#question ' + $q.id + ' total=' + $q.total + ' pass=' + $q.pass + ' partial=' + $q.partial + ' fail=' + $q.fail) }
    foreach ($it in $items) {
        $rs = ''
        if (@($it.reasons).Count -gt 0) { $rs = ' reasons=' + (@($it.reasons) -join ',') }
        Write-Output ('#item ' + $it.file + ' model=' + $it.model + ' q=' + $it.question + ' score=' + $it.score + $rs)
    }
    foreach ($w in $warnings) { Write-Output ('#warning ' + $w) }
} elseif ($Json -or -not $Table) {
    $envelope | ConvertTo-Json -Depth 12
}
exit 0
