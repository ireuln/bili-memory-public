# 把扩展导出的 bili-impression-*.json 合并进 <Archive>（默认 %USERPROFILE%\B站归档，可传 -Archive）
# 只处理观看记录（views），按统一语义键（BV / PGC aid / 专栏·直播 oid）去重；处理后把文件移到 DoneDir
# （默认 <Archive>\导出\已导入 保持旧调用兼容；托盘文件桥会传 config.ArchiveBridge.DoneDir）
param(
  [string]$DumpDir = "$env:USERPROFILE\Downloads",
  [string]$Archive = '',
  [string]$DoneDir = '',
  [string]$ResultPath = '',
  [string]$ManifestPath = '',
  [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($Archive)) { $Archive = Join-Path $env:USERPROFILE 'B站归档' }
$watchDir = Join-Path $Archive '观看记录'
$doneDir = if (-not [string]::IsNullOrWhiteSpace($DoneDir)) { $DoneDir } else { Join-Path $Archive '导出\已导入' }
if (-not (Test-Path $watchDir)) { throw "找不到 $watchDir" }

# 采集端对 PGC 写 bvid="", aid=<id>；扩展写 bvid="ep...", oid=<id>。
# 两者是同一观看，必须落成一个规范键，否则会重复计数。
function Get-ViewKey {
  param($Record, [long]$Sec)
  if ($null -eq $Record) { return $null }
  $bvid = if ($null -eq $Record.bvid) { '' } else { ([string]$Record.bvid).Trim() }
  $biz = if ($null -eq $Record.business) { '' } else { ([string]$Record.business).ToLowerInvariant() }
  $aidText = if ($null -eq $Record.aid) { '' } else { [string]$Record.aid }
  $oidText = if ($null -eq $Record.oid) { '' } else { [string]$Record.oid }
  $hasAid = $aidText -match '^[1-9][0-9]*$'
  $hasOid = $oidText -match '^[1-9][0-9]*$'

  if ($biz -eq 'pgc' -or $bvid -match '^ep\d+$') {
    if ($hasAid) { return "pgc:$aidText|$Sec" }
    if ($hasOid) { return "pgc:$oidText|$Sec" }
    if ($bvid) { return "pgc-bvid:$bvid|$Sec" }
    return $null
  }
  if ($biz -in @('article', 'live') -or $bvid -match '^(cv|live)\d+$') {
    $kind = $biz
    $id = $null
    if ($hasAid) { $id = $aidText }
    elseif ($hasOid) { $id = $oidText }
    elseif ($bvid -match '^(cv|live)(\d+)$') {
      if (-not $kind) { $kind = if ($Matches[1] -eq 'live') { 'live' } else { 'article' } }
      $id = $Matches[2]
    }
    if ($kind -in @('article', 'live') -and $id) { return "${kind}:$id|$Sec" }
  }
  if ($bvid) { return "$bvid|$Sec" }
  return $null
}

function Add-MonthRows {
  param([string]$Path, [string[]]$Lines)
  $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
  $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::OpenOrCreate, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::None)
  try {
    if ($fs.Length -gt 0) {
      [void]$fs.Seek(-1, [System.IO.SeekOrigin]::End)
      $lastByte = $fs.ReadByte()
      if ($lastByte -ne 10) {
        [void]$fs.Seek(0, [System.IO.SeekOrigin]::End)
        $fs.WriteByte(10)
      }
    }
    [void]$fs.Seek(0, [System.IO.SeekOrigin]::End)
    $payload = ($Lines -join "`n") + "`n"
    $bytes = $utf8NoBom.GetBytes($payload)
    $fs.Write($bytes, 0, $bytes.Length)
    $fs.Flush($true)
  } finally {
    $fs.Dispose()
  }
}

$onlyNames = $null
if ($ManifestPath) {
  if (-not (Test-Path -LiteralPath $ManifestPath)) { throw "找不到导入清单 $ManifestPath" }
  $onlyNames = New-Object 'System.Collections.Generic.HashSet[string]'
  foreach ($line in [System.IO.File]::ReadLines($ManifestPath, [System.Text.Encoding]::UTF8)) {
    if ($line.Trim()) { [void]$onlyNames.Add($line.Trim()) }
  }
}
$candidates = @(Get-ChildItem $DumpDir -Filter 'bili-impression-*.json' -File -ErrorAction SilentlyContinue |
  Where-Object { $null -eq $onlyNames -or $onlyNames.Contains($_.Name) } |
  Sort-Object LastWriteTime)
if ($candidates.Count -eq 0) { Write-Host '没有待导入的导出文件'; exit 0 }

$mutex = $null
$acquired = $false
try {
  if (-not $DryRun) {
    # Named mutex: one writer across processes; released by OS if the process dies.
    $mutex = New-Object System.Threading.Mutex -ArgumentList @($false, 'Local\BiliImpressionImportExport')
    try { $acquired = $mutex.WaitOne(0) }
    catch [System.Threading.AbandonedMutexException] { $acquired = $true }
    if (-not $acquired) { throw '另一个导入进程正在运行，本次未做任何改动' }
  }

  # 现有键集合（仅月表；旧 ext PGC 行已迁移成 aid/oid，可与空 bvid 采集行对齐）。
  $seen = New-Object 'System.Collections.Generic.HashSet[string]'
  $badArchive = 0
  $existingMonths = @(Get-ChildItem $watchDir -Filter '*.jsonl' -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match '^\d{4}-\d{2}\.jsonl$' })
  foreach ($mf in $existingMonths) {
    foreach ($line in [System.IO.File]::ReadLines($mf.FullName, [System.Text.Encoding]::UTF8)) {
      if (-not $line.Trim()) { continue }
      try {
        $o = $line | ConvertFrom-Json
        $sec = [long]$o.view_at
        $k = Get-ViewKey -Record $o -Sec $sec
        if ($k) { [void]$seen.Add($k) } else { $badArchive++ }
      } catch { $badArchive++ }
    }
  }
  if ($badArchive -gt 0) { Write-Host "警告：归档月表有 $badArchive 行缺少有效视图键或无法解析（已忽略）" }
  Write-Host "已有观看记录键：$($seen.Count)"

  $totalIn = 0
  $totalNew = 0
  $skippedFiles = 0
  $invalidRecords = 0
  $fileResults = New-Object System.Collections.Generic.List[object]
  foreach ($f in $candidates) {
    # Only full/inc data exports belong here. Log exports share the prefix and
    # must stay wherever they are (usually Downloads).
    if ($f.Name -notmatch '^bili-impression-(full|inc)-') {
      $skippedFiles++
      $fileResults.Add([ordered]@{ name = $f.Name; status = 'skipped'; reason = 'not-full-or-inc'; views = 0; added = 0; invalid = 0 })
      Write-Host ("{0}: 跳过（不是 full/inc 数据导出）" -f $f.Name)
      continue
    }
    try {
      $j = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    } catch {
      $skippedFiles++
      $fileResults.Add([ordered]@{ name = $f.Name; status = 'skipped'; reason = 'invalid-json'; views = 0; added = 0; invalid = 0 })
      Write-Host ("{0}: 跳过（JSON 无法解析）" -f $f.Name)
      continue
    }
    if ($null -eq $j.views -or -not ($j.views -is [System.Array])) {
      $skippedFiles++
      $fileResults.Add([ordered]@{ name = $f.Name; status = 'skipped'; reason = 'missing-views-array'; views = 0; added = 0; invalid = 0 })
      Write-Host ("{0}: 跳过（没有 views 数组）" -f $f.Name)
      continue
    }
    $views = @($j.views)
    $totalIn += $views.Count
    $byMonth = @{}
    $fileNew = 0
    $fileInvalid = 0
    foreach ($v in $views) {
      try {
        if ($null -eq $v -or $null -eq $v.at) { throw 'missing at' }
        $bvid = if ($null -eq $v.bvid) { '' } else { ([string]$v.bvid).Trim() }
        if (-not $bvid) { throw 'missing bvid' }
        $ms = [long]$v.at
        if ($ms -le 0) { throw 'invalid at' }
        $sec = [long][math]::Floor($ms / 1000)
        $k = Get-ViewKey -Record $v -Sec $sec
        if (-not $k) { throw 'no identity' }
        if ($seen.Contains($k)) { continue }
        $month = [DateTimeOffset]::FromUnixTimeMilliseconds($ms).ToString('yyyy-MM', [System.Globalization.CultureInfo]::InvariantCulture)

        $progress = 0
        if ($null -ne $v.progress) { $progress = [int]$v.progress }
        $duration = 0
        if ($null -ne $v.duration) { $duration = [int]$v.duration }
        $completion = 0.0
        if ($duration -gt 0) { $completion = [math]::Round($progress / $duration, 4) }
        $business = if ($null -eq $v.business) { '' } else { [string]$v.business }

        $row = [ordered]@{
          view_at    = $sec
          bvid       = $bvid
          title      = [string]$v.title
          author     = [string]$v.author
          author_mid = [long]$v.authorMid
          tag        = [string]$v.tag
          duration   = $duration
          progress   = $progress
          is_finish  = [int]$v.isFinish
          completion = $completion
          completed  = ($completion -ge 0.95)
          videos     = [int]$v.videos
          business   = $business
          source     = 'ext'
        }
        # Keep the stable non-BV id for future dedupe. PGC also gets aid (the tray's field name).
        if ($business -in @('pgc', 'article', 'live') -and $null -ne $v.oid) {
          $oidNum = [long]$v.oid
          if ($oidNum -gt 0) {
            $row['oid'] = $oidNum
            if ($business -eq 'pgc') { $row['aid'] = $oidNum }
          }
        }
        $line = ($row | ConvertTo-Json -Compress)
        if (-not $byMonth.ContainsKey($month)) { $byMonth[$month] = New-Object System.Collections.Generic.List[string] }
        $byMonth[$month].Add($line)
        [void]$seen.Add($k)
        $totalNew++
        $fileNew++
      } catch {
        $fileInvalid++
        $invalidRecords++
        continue
      }
    }

    $destPath = ''
    if (-not $DryRun) {
      if (-not (Test-Path -LiteralPath $doneDir)) { New-Item -ItemType Directory -Force -Path $doneDir | Out-Null }
      foreach ($m in $byMonth.Keys) {
        $path = Join-Path $watchDir "$m.jsonl"
        Add-MonthRows -Path $path -Lines $byMonth[$m].ToArray()
      }
      $dest = Join-Path $doneDir $f.Name
      if (Test-Path -LiteralPath $dest) {
        $base = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
        $ext = [System.IO.Path]::GetExtension($f.Name)
        $dest = Join-Path $doneDir ("{0}.{1}{2}" -f $base, [guid]::NewGuid().ToString('N').Substring(0, 8), $ext)
      }
      Move-Item -LiteralPath $f.FullName -Destination $dest
      $destPath = [string]$dest
    }
    $fileResults.Add([ordered]@{
      name = $f.Name
      status = $(if ($DryRun) { 'dry-run' } else { 'imported' })
      reason = ''
      views = $views.Count
      added = $fileNew
      invalid = $fileInvalid
      destination = $destPath
    })
    $suffix = if ($fileInvalid -gt 0) { "，无效记录=$fileInvalid" } else { '' }
    Write-Host ("{0}: views={1} 新增={2}{3}" -f $f.Name, $views.Count, $fileNew, $suffix)
  }

  $summary = "完成：读入 {0} 条，新增 {1} 条，跳过文件 {2} 个" -f $totalIn, $totalNew, $skippedFiles
  if ($invalidRecords -gt 0) { $summary += "，无效记录 $invalidRecords 条" }
  Write-Host $summary
  if ($ResultPath) {
    $structured = [ordered]@{
      ok = $true
      dryRun = [bool]$DryRun
      completedAt = (Get-Date).ToString('o')
      totalViews = $totalIn
      totalAdded = $totalNew
      skippedFiles = $skippedFiles
      invalidRecords = $invalidRecords
      files = @($fileResults.ToArray())
    }
    . (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'lib\atomic-file.ps1')
    [void](Write-BiliJsonAtomic -Path $ResultPath -Value $structured -Depth 8)
  }
} finally {
  if ($acquired -and $null -ne $mutex) {
    try { $mutex.ReleaseMutex() } catch { }
  }
  if ($null -ne $mutex) { $mutex.Dispose() }
}
