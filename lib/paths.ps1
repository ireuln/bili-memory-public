# lib\paths.ps1 -- script-name to location map for the grouped scripts\ tree.
# ASCII-only on purpose (Windows PowerShell 5.1 reads BOM-less .ps1 as ANSI).
# Get-BiliScriptPath keeps the old flat layout working as a fallback, which is
# what isolated test fixtures with copied scripts rely on.

$script:BiliScriptMap = @{
    'collect.ps1'          = 'scripts\collect.ps1'
    'run-task.ps1'         = 'scripts\run-task.ps1'
    'tray.ps1'             = 'scripts\tray.ps1'
    'settings-server.ps1'  = 'scripts\settings-server.ps1'
    'setup.ps1'            = 'scripts\setup.ps1'
    'uninstall.ps1'        = 'scripts\uninstall.ps1'
    'query.ps1'            = 'scripts\query.ps1'
    'open-bimpression.ps1' = 'scripts\open-bimpression.ps1'

    'actions.ps1'          = 'scripts\ai\actions.ps1'
    'ai-index.ps1'         = 'scripts\ai\ai-index.ps1'
    'ai-setup.ps1'         = 'scripts\ai\ai-setup.ps1'
    'preset.ps1'           = 'scripts\ai\preset.ps1'
    'signals.ps1'          = 'scripts\ai\signals.ps1'
    'eval.ps1'             = 'scripts\ai\eval.ps1'
    'revisit.ps1'          = 'scripts\ai\revisit.ps1'

    'backup-cold.ps1'      = 'scripts\ops\backup-cold.ps1'
    'backup-package.ps1'   = 'scripts\ops\backup-package.ps1'
    'restore.ps1'          = 'scripts\ops\restore.ps1'
    'register-task.ps1'    = 'scripts\ops\register-task.ps1'
    'doctor.ps1'           = 'scripts\ops\doctor.ps1'
    'selftest.ps1'         = 'scripts\ops\selftest.ps1'
    'verify-files.ps1'     = 'scripts\ops\verify-files.ps1'
    'check-update.ps1'     = 'scripts\ops\check-update.ps1'
    'export.ps1'           = 'scripts\ops\export.ps1'
    'report.ps1'           = 'scripts\ops\report.ps1'

    'share.ps1'            = 'scripts\ui\share.ps1'
    'gui-smoke.ps1'        = 'scripts\ui\gui-smoke.ps1'
    'gui-uia.ps1'          = 'scripts\ui\gui-uia.ps1'

    'fetch.ps1'            = 'scripts\ext\fetch.ps1'
    'fetch-media.ps1'      = 'scripts\ext\fetch-media.ps1'
    'fetch-covers-hd.ps1'  = 'scripts\ext\fetch-covers-hd.ps1'
    'archive-articles.ps1' = 'scripts\ext\archive-articles.ps1'
    'watch-ups.ps1'        = 'scripts\ext\watch-ups.ps1'
    'watch-comments.ps1'   = 'scripts\ext\watch-comments.ps1'
    'content-write.ps1'    = 'scripts\ext\content-write.ps1'
    'drafts.ps1'           = 'scripts\ext\drafts.ps1'

    'build-exe.ps1'        = 'build\build-exe.ps1'
    'build-installer.ps1'  = 'build\build-installer.ps1'
    'build-release.ps1'    = 'build\build-release.ps1'
    'make-icon.ps1'        = 'build\make-icon.ps1'
}

function Get-BiliScriptPath {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [string]$Root = ''
    )
    if (-not $Root) {
        if ($script:Root) { $Root = $script:Root }
        elseif ($script:BiliRepoRoot) { $Root = $script:BiliRepoRoot }
        else { $Root = (Get-Location).Path }
    }
    $rel = $script:BiliScriptMap[$Name]
    if ($rel) {
        $mapped = Join-Path $Root $rel
        if (Test-Path -LiteralPath $mapped) { return $mapped }
        $flat = Join-Path $Root $Name
        if (Test-Path -LiteralPath $flat) { return $flat }
        return $mapped
    }
    return (Join-Path $Root $Name)
}
