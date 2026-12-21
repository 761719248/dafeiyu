<#
.SYNOPSIS
    Blender 宠物桥·台词队列生产者（perch-bridge，作者 Codex）
.DESCRIPTION
    由 ensure-bridge.ps1 步6挂点每 5 分钟调用（同目录存在本脚本即被调用）。职责：
      1. 盯 bridge task-log.jsonl 的新 result-reported 事件：
         reminder-*    → kind=reminder（生活管家提醒到期，text=提醒文本原文）
         status-panel-* → kind=status（活体面板摘要，text=面板摘要原文）
         其他任务（task-*）不进宠物桥——任务结果归鱼播报，宠物不重复嘴
      2. 追加进 state\perch-bridge.json 的 queue 数组（生产者为唯一写者，只追加）
      3. 去重：state\perch-notified.json 记录已入队 id；超 24 小时的事件静默标记不入队
      4. 每类每轮最多 5 条；日志 logs\perch-bridge-producer.log，无事件静默
    退出码：恒 0（挂点脚本不因单项失败中断）
.NOTES
    PowerShell 5.1 兼容；UTF-8 with BOM。perch-bridge.json 与 perch-notified.json
    写回无 BOM UTF8。ts 约定：epoch 毫秒（UTC 基准），契约见 perch-bridge契约.md。
#>
$ErrorActionPreference = 'Continue'

$ExtDir       = 'E:\dsh-home\鱼体扩展'
$StateDir     = Join-Path $ExtDir 'state'
$LogFile      = Join-Path $ExtDir 'logs\perch-bridge-producer.log'
$BridgeJson   = Join-Path $StateDir 'perch-bridge.json'
$NotifiedFile = Join-Path $StateDir 'perch-notified.json'
$TaskLog      = 'E:\dsh-home\.dsh\dsh-pet\bridge\task-log.jsonl'
$NoBom        = New-Object System.Text.UTF8Encoding($false)
$ExpireMs     = 24 * 3600 * 1000

function Write-PbLog { param([string]$Msg)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    Write-Output $line
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch {}
}
function Read-JsonFile { param([string]$Path)
    try { if (Test-Path -LiteralPath $Path) { return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json) } } catch {}
    return $null
}
if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }

$nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()

# ---- 读已入队状态（局部数组承载，规避 PSCustomObject 属性后补坑）----
$notified = Read-JsonFile $NotifiedFile
$seeded = $false
$fedIds = @()
if ($notified) {
    if ($notified.seeded) { $seeded = $true }
    if ($notified.ids) { foreach ($x in @($notified.ids)) { $fedIds += [string]$x } }
}

# ---- 收集候选事件 ----
$cands = @()
if (Test-Path -LiteralPath $TaskLog) {
    foreach ($line in @(Get-Content -LiteralPath $TaskLog -Encoding UTF8)) {
        if (-not $line.Trim()) { continue }
        try { $e = $line | ConvertFrom-Json } catch { continue }
        if ($e.type -ne 'result-reported' -or -not $e.taskId) { continue }
        $tid = [string]$e.taskId
        $kind = $null
        if ($tid -like 'reminder-*') { $kind = 'reminder' }
        elseif ($tid -like 'status-panel-*') { $kind = 'status' }
        if (-not $kind) { continue }
        $ets = $nowMs
        if ($e.ts) { $ets = [long]$e.ts }
        $cands += [pscustomobject]@{ id = $tid; kind = $kind; result = ([string]$e.result -replace '\s+', ' '); ts = $ets }
    }
}

# ---- 首轮播种：已有事件全部静默标记 ----
if (-not $seeded) {
    foreach ($c in $cands) { $fedIds += $c.id }
    $seeded = $true
    [System.IO.File]::WriteAllText($NotifiedFile, ([pscustomobject]@{ seeded = $seeded; ids = @($fedIds) } | ConvertTo-Json -Depth 3), $NoBom)
    Write-PbLog ('seeded：' + $cands.Count + ' 条既有事件静默标记')
    exit 0
}

# ---- 读/建队列文件 ----
$bridge = Read-JsonFile $BridgeJson
if (-not $bridge -or -not ($bridge.PSObject.Properties['queue'])) {
    $bridge = [pscustomobject]@{ queue = @() }
}
$queue = @($bridge.queue)

# ---- 入队 ----
$remFed = 0
$staFed = 0
foreach ($c in $cands) {
    if ($fedIds -contains $c.id) { continue }
    if ($c.kind -eq 'reminder' -and $remFed -ge 5) { continue }
    if ($c.kind -eq 'status' -and $staFed -ge 5) { continue }
    if (($nowMs - $c.ts) -gt $ExpireMs) {
        $fedIds += $c.id
        Write-PbLog ('过期静默标记 ' + $c.id)
        continue
    }
    $text = $c.result
    if ($text.Length -gt 300) { $text = $text.Substring(0, 300) }
    $queue += [pscustomobject]@{ id = $c.id; text = $text; kind = $c.kind; ts = $c.ts }
    $fedIds += $c.id
    if ($c.kind -eq 'reminder') { $remFed++ } else { $staFed++ }
    Write-PbLog ('已入队 ' + $c.kind + ' ' + $c.id)
}

if (($remFed + $staFed) -gt 0) {
    [System.IO.File]::WriteAllText($BridgeJson, ([pscustomobject]@{ queue = $queue } | ConvertTo-Json -Depth 5), $NoBom)
}
[System.IO.File]::WriteAllText($NotifiedFile, ([pscustomobject]@{ seeded = $seeded; ids = @($fedIds) } | ConvertTo-Json -Depth 3), $NoBom)
exit 0