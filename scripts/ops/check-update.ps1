#requires -version 5.1
<#
  Read-only update check. It does NOT download or replace anything.

    powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\scripts\ops\check-update.ps1
    ... -Quiet     (exit code only: 0 up to date, 1 newer, 2 check failed)

  Uses version.json -> repo and GitHub's public releases API. No telemetry:
  the only request is to api.github.com, and only when you run this script.
#>
[CmdletBinding()]
param(
    [switch]$Quiet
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
$InfoFile = Join-Path $Root 'version.json'
if (-not (Test-Path $InfoFile)) { if (-not $Quiet) { Write-Host '缺少 version.json，无法检查更新。' }; exit 2 }
$Info = [System.IO.File]::ReadAllText($InfoFile, [System.Text.Encoding]::UTF8) | ConvertFrom-Json

$current = [string]$Info.version
$repoUrl = [string]$Info.repo
$m = [regex]::Match($repoUrl, 'github\.com/([^/]+)/([^/#]+)')
if (-not $m.Success) { if (-not $Quiet) { Write-Host 'version.json 里的 repo 不是 GitHub 地址。' }; exit 2 }
$api = 'https://api.github.com/repos/' + $m.Groups[1].Value + '/' + $m.Groups[2].Value + '/releases/latest'

$headers = @{ 'User-Agent' = 'bili-memory-update-check'; 'Accept' = 'application/vnd.github+json' }
try {
    $release = Invoke-RestMethod -Uri $api -Headers $headers -TimeoutSec 20
} catch {
    if (-not $Quiet) {
        Write-Host ('检查更新失败：' + $_.Exception.Message) -ForegroundColor Yellow
        Write-Host ('仓库地址：' + $repoUrl)
    }
    exit 2
}

$latest = ([string]$release.tag_name).TrimStart('v', 'V')
$latestCore = ($latest -split '-')[0]
$currentCore = ($current -split '-')[0]
$newer = $false
try { $newer = ([version]$latestCore -gt [version]$currentCore) } catch { $newer = ($latestCore -ne $currentCore) }

if ($Quiet) {
    if ($newer) { exit 1 } else { exit 0 }
}

Write-Host ('当前版本：' + $current)
Write-Host ('最新版本：' + $latest)
if ($newer) {
    Write-Host ('发现新版本：' + $release.html_url) -ForegroundColor Green
    Write-Host '先退出托盘，替换脚本即可；config.json 和数据目录不用动。'
    exit 1
}
Write-Host '已是最新版本。' -ForegroundColor Green
exit 0
