#requires -version 5.1
<#
  Behaviour tests for lib\updyn.ps1 (pure helpers used by collect.ps1 -UpDynamics).
  Pester 3.x syntax; no network, no browser. Covers: target merge across groups
  (any special row wins), -All/-Max, and the persistence primitives that
  collect.ps1 relies on to fail loudly (append throws, snapshot write is atomic
  and cleans its temp file on failure).
#>

$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $root 'lib\updyn.ps1')

$script:tmpUpdyn = Join-Path ([System.IO.Path]::GetTempPath()) ('updyn-tests-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $script:tmpUpdyn -Force | Out-Null
$script:encNoBom = New-Object System.Text.UTF8Encoding($false)

Describe 'lib\updyn.ps1 Get-UpDynTargets' {
    $spTag = ([string]([char]0x7279)) + ([string]([char]0x522b)) + ([string]([char]0x5173)) + ([string]([char]0x6ce8))
    $daily = 'daily-group'
    $follow = Join-Path $script:tmpUpdyn 'members.jsonl'
    $lines = @(
        ([ordered]@{ tagid = -10; tag = $spTag; mid = '1'; uname = 'U1'; follow_time = 1 } | ConvertTo-Json -Compress),
        ([ordered]@{ tagid = 5; tag = $daily; mid = '2'; uname = 'U2'; follow_time = 1 } | ConvertTo-Json -Compress),
        ([ordered]@{ tagid = 5; tag = $spTag; mid = '3'; uname = 'U3'; follow_time = 1 } | ConvertTo-Json -Compress),
        ([ordered]@{ tagid = 5; tag = $daily; mid = '1'; uname = 'U1'; follow_time = 1 } | ConvertTo-Json -Compress),
        ([ordered]@{ tagid = 5; tag = $spTag; mid = '2'; uname = 'U2'; follow_time = 1 } | ConvertTo-Json -Compress),
        ([ordered]@{ tagid = -10; tag = 'other'; mid = '4'; uname = 'U4'; follow_time = 1 } | ConvertTo-Json -Compress),
        '{bad json line',
        ([ordered]@{ tagid = 5; tag = $daily; mid = '6'; uname = 'U6'; follow_time = 1 } | ConvertTo-Json -Compress)
    )
    [System.IO.File]::WriteAllLines($follow, $lines, $script:encNoBom)

    It 'keeps only special rows by default and de-duplicates mids' {
        $t = @(Get-UpDynTargets -FollowFile $follow)
        (@($t | ForEach-Object { $_.mid }) -join ',') | Should Be '1,3,2,4'
        foreach ($x in $t) { $x.isSpecial | Should Be $true }
        @($t | Where-Object { $_.mid -eq '1' }).Count | Should Be 1
    }

    It 'with -All includes non-special members and lets any special row mark the mid' {
        $t = @(Get-UpDynTargets -FollowFile $follow -All)
        (@($t | ForEach-Object { $_.mid }) -join ',') | Should Be '1,2,3,4,6'
        $u2 = @($t | Where-Object { $_.mid -eq '2' })[0]
        $u2.isSpecial | Should Be $true
        $u6 = @($t | Where-Object { $_.mid -eq '6' })[0]
        $u6.isSpecial | Should Be $false
        $u4 = @($t | Where-Object { $_.mid -eq '4' })[0]
        $u4.isSpecial | Should Be $true
    }

    It 'applies -Max only after merging and returns nothing for a missing file' {
        $t = @(Get-UpDynTargets -FollowFile $follow -All -Max 2)
        (@($t | ForEach-Object { $_.mid }) -join ',') | Should Be '1,2'
        (@(Get-UpDynTargets -FollowFile (Join-Path $script:tmpUpdyn 'nope.jsonl'))).Count | Should Be 0
    }
}

Describe 'lib\updyn.ps1 persistence primitives' {
    It 'Write-UpDynRows appends verbatim UTF-8 text and throws on an unwritable target' {
        $p = Join-Path $script:tmpUpdyn 'days.jsonl'
        Write-UpDynRows -Path $p -Text ("one`n") -Encoding $script:encNoBom
        Write-UpDynRows -Path $p -Text ("two`n") -Encoding $script:encNoBom
        [System.IO.File]::ReadAllText($p, [System.Text.Encoding]::UTF8) | Should Be ("one`ntwo`n")
        $dir = Join-Path $script:tmpUpdyn 'not-a-file'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        { Write-UpDynRows -Path $dir -Text 'x' -Encoding $script:encNoBom } | Should Throw
    }

    It 'Write-UpDynSnapshot creates, replaces atomically and leaves no temp files' {
        $d = Join-Path $script:tmpUpdyn 'snap'
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        $dest = Write-UpDynSnapshot -Dir $d -Mid '7001' -Json '{"v":1}' -Encoding $script:encNoBom
        $dest | Should Be (Join-Path $d '7001.json')
        [System.IO.File]::ReadAllText($dest, [System.Text.Encoding]::UTF8) | Should Be '{"v":1}'
        [void](Write-UpDynSnapshot -Dir $d -Mid '7001' -Json '{"v":2}' -Encoding $script:encNoBom)
        [System.IO.File]::ReadAllText($dest, [System.Text.Encoding]::UTF8) | Should Be '{"v":2}'
        @(Get-ChildItem -LiteralPath $d -Filter '.updyn-*.tmp' -Force).Count | Should Be 0
    }

    It 'Write-UpDynSnapshot throws when the destination is blocked and cleans its temp file' {
        $d = Join-Path $script:tmpUpdyn 'snapfail'
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        # A directory that occupies the destination name makes Move/Replace fail.
        New-Item -ItemType Directory -Path (Join-Path $d '8001.json') -Force | Out-Null
        { Write-UpDynSnapshot -Dir $d -Mid '8001' -Json '{"v":1}' -Encoding $script:encNoBom } | Should Throw
        @(Get-ChildItem -LiteralPath $d -Filter '.updyn-*.tmp' -Force).Count | Should Be 0
        @(Get-ChildItem -LiteralPath $d -Filter '*.json' -Force).Count | Should Be 1
    }
}

Describe 'lib\updyn.ps1 cleanup' {
    It 'removes the temporary fixture root' {
        Remove-Item -LiteralPath $script:tmpUpdyn -Recurse -Force -ErrorAction SilentlyContinue
        (Test-Path -LiteralPath $script:tmpUpdyn) | Should Be $false
    }
}
