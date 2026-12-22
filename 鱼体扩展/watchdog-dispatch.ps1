<#
.SYNOPSIS
    桥接看门狗·派发脚本（P1，作者 Codex）
.DESCRIPTION
    由 ensure-bridge.ps1 步2 每 5 分钟调用（同目录挂点）。职责：
      1. 扫 bridge inbox 的新 pending 任务 → orca agent send 派给执行体
         （默认 claude；描述前缀 [target:codex] 可改派 codex；每轮最多派 3 条。
         P5 起用 agent send：orchestration send 在计划任务裸上下文无发信人身份可用）
      2. 幂等：state\dispatched.json 登记已派任务；发送失败不登记，下轮重试
      2a. 取消（Codex，2026-12-22；12-23 放宽）：描述以 取消任务 加冒号或空白开头→不派发；按文本中 task-id 片段
          （task-数字，可带 -后缀）把目标标 done、resolution=用户取消；无片段或片段不存在则
          取最近一条 pending（排除取消条目自身，id 数字后缀大者新）；取消条目自身也标 done。
          取消不占每轮 3 条派发配额。
      2b. 优先级（Codex，2026-12-22）：描述前缀 [P0:]/[P1:]（可先于或后于 [target:] 前缀，
          循环剥离）——P0 排最前派发；P1 与无前缀同为默认级（裁決：P1 语义即普通级）；
          同级按 inbox 原序（稳定排序）。派发文本剥掉优先级前缀。
      3. 对账：task-log.jsonl 已有 result-reported 而 inbox 仍 pending 的已派任务 → 标 done
         （派发前先预对账：task-log 已回报的 pending 任务不派新单，直接走对账标 done）
         （快速读改写，单次写回；monitor 只写 inbox 不改状态，故由看门狗闭环）
      4. 日志：logs\watchdog-dispatch.log，无事件静默；超 500KB 轮转为 .old
    退出码：0=正常（含无事件），1=内部错误（inbox 解析失败等）
.NOTES
    PowerShell 5.1 兼容；UTF-8 with BOM。inbox 写回用无 BOM UTF8（monitor 的 JSON.parse 怕 BOM）。
#>
$ErrorActionPreference = 'Stop'

$ExtDir         = 'E:\dsh-home\鱼体扩展'
$StateDir       = Join-Path $ExtDir 'state'
$RegFile        = Join-Path $StateDir 'dispatched.json'
$LogDir         = Join-Path $ExtDir 'logs'
$LogFile        = Join-Path $LogDir 'watchdog-dispatch.log'
$BridgeDir      = 'E:\dsh-home\.dsh\dsh-pet\bridge'
$InboxFile      = Join-Path $BridgeDir 'task-inbox.json'
$TaskLog        = Join-Path $BridgeDir 'task-log.jsonl'
$OrcaExe        = 'C:\Users\Administrator\AppData\Local\Programs\orca\resources\bin\orca.exe'
$NodeExe        = 'C:\Users\Administrator\.workbuddy\binaries\node\versions\22.23.4-6\node.exe'
$BridgeServerJs = Join-Path $BridgeDir 'bridge-server.js'
$TargetClaude   = 'orca_session_id:1ae58fb1-45e2-4be9-b437-d45e3ffad267'
$TargetCodex    = 'orca_session_id:52eae030-9d4b-4d52-8053-19890969cf71'
# agent send 用裸会话 id（不带 orca_session_id: 前缀）
$TargetClaudeRaw = '1ae58fb1-45e2-4be9-b437-d45e3ffad267'
$TargetCodexRaw  = '52eae030-9d4b-4d52-8053-19890969cf71'
$NoBom          = New-Object System.Text.UTF8Encoding($false)

if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
if (-not (Test-Path -LiteralPath $LogDir))   { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }

function Write-WdLog { param([string]$Msg)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch {}
}

try {
    if ((Test-Path -LiteralPath $LogFile) -and ((Get-Item -LiteralPath $LogFile).Length -gt 500KB)) {
        Move-Item -LiteralPath $LogFile -Destination ($LogFile + '.old') -Force
    }
} catch {}

function Read-JsonSafe { param([string]$Path)
    try {
        if (Test-Path -LiteralPath $Path) {
            return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
        }
    } catch {}
    return $null
}

$inbox = Read-JsonSafe $InboxFile
if ($null -eq $inbox -or $null -eq $inbox.tasks) {
    Write-WdLog 'ERROR inbox 解析失败或缺 tasks 字段'
    exit 1
}

$reg = Read-JsonSafe $RegFile
if ($null -eq $reg) { $reg = [pscustomobject]@{ ids = [pscustomobject]@{} } }
if ($null -eq $reg.ids) { $reg.ids = [pscustomobject]@{} }

# ---- 0. 预对账：task-log 已回报 result 的 pending 任务不派新单（P5 后补，Codex） ----
$reportedIds = @()
if (Test-Path -LiteralPath $TaskLog) {
    try {
        foreach ($line in @(Get-Content -LiteralPath $TaskLog -Encoding UTF8)) {
            if (-not $line.Trim()) { continue }
            try { $e = $line | ConvertFrom-Json } catch { continue }
            if ($e.type -eq 'result-reported' -and $e.taskId) { $reportedIds += [string]$e.taskId }
        }
    } catch { Write-WdLog ('ERROR task-log 读取失败: ' + $_.Exception.Message) }
}
# ---- 1a. 取消指令（描述以 取消任务: 开头）：不派发，标目标与本条 done ----
$inboxChanged = $false
$pendingAll = @($inbox.tasks | Where-Object { $_.status -eq 'pending' })
$cancelItems = @($pendingAll | Where-Object { ([string]$_.description).Trim() -match '^取消任务(\s*[:：]|\s)' })
$dispatchQueue = @($pendingAll | Where-Object { ([string]$_.description).Trim() -notmatch '^取消任务(\s*[:：]|\s)' })
foreach ($t in $cancelItems) {
    $cid = [string]$t.id
    $cdesc = ([string]$t.description).Trim()
    $m = [regex]::Match($cdesc, 'task-\d+(?:-[a-z0-9]+)?')
    $target = $null
    if ($m.Success) {
        $hit = @($inbox.tasks | Where-Object { ([string]$_.id) -eq $m.Value -and $_.status -ne 'done' })
        if ($hit.Count -gt 0) { $target = $hit[0] }
    }
    if (-not $target) {
        # 无 id 片段或片段不存在：取最近一条 pending（$dispatchQueue 已排除取消条目自身）
        if ($dispatchQueue.Count -gt 0) {
            $target = $dispatchQueue | Sort-Object { $mm = [regex]::Match([string]$_.id, '\d+'); if ($mm.Success) { [long]$mm.Value } else { 0 } } | Select-Object -Last 1
        }
    }
    if ($target) {
        $target.status = 'done'
        $target | Add-Member -NotePropertyName 'resolution' -NotePropertyValue '用户取消' -Force
        Write-WdLog ('CANCEL ' + [string]$target.id + ' <- ' + $cid)
    } else {
        Write-WdLog ('WARN CANCEL 目标未找到（id 片段缺失或不存在） <- ' + $cid)
    }
    $t.status = 'done'
    $t | Add-Member -NotePropertyName 'resolution' -NotePropertyValue ('取消指令已处理：' + $(if ($target) { [string]$target.id } else { '目标未找到' })) -Force
    $inboxChanged = $true
}

# ---- 1b. 优先级与目标前缀剥离（P0=0 先派；P1 与无前缀=1 默认级；稳定排序） ----
$dispatchable = @()
foreach ($t in $dispatchQueue) {
    if ($t.status -ne 'pending') { continue }  # 1a 取消段可能刚把它标 done（快照复查）
    $tid0 = [string]$t.id
    if ($reg.ids.PSObject.Properties[$tid0]) { continue }
    if ($reportedIds -contains $tid0) { continue }  # 已回报的留给对账段标 done，不重复派发
    $d0 = ([string]$t.description).Trim()
    $rank = 1
    $targetRaw = $TargetClaudeRaw
    $toName = 'claude'
    $clean0 = $d0
    for ($k = 0; $k -lt 3; $k++) {
        if ($clean0 -match '^\[(P0|P1):\]\s*') {
            if ($Matches[1] -eq 'P0') { $rank = 0 }
            $clean0 = ($clean0 -replace '^\[(P0|P1):\]\s*', '')
            continue
        }
        if ($clean0 -match '^\[target:(claude|codex)\]\s*') {
            if ($Matches[1] -eq 'codex') { $targetRaw = $TargetCodexRaw; $toName = 'codex' }
            $clean0 = ($clean0 -replace '^\[target:(claude|codex)\]\s*', '')
            continue
        }
        break
    }
    $dispatchable += [pscustomobject]@{ Task = $t; Rank = $rank; Idx = $dispatchable.Count; Clean = $clean0; TRaw = $targetRaw; TName = $toName }
}

# ---- 1c. 派发（每轮最多 3 条，P0 先） ----
$dispatched = 0
foreach ($item in (@($dispatchable) | Sort-Object Rank, Idx)) {
    if ($dispatched -ge 3) { break }
    $t = $item.Task
    $tid = [string]$t.id
    $cleanDesc = $item.Clean
    $targetRaw = $item.TRaw
    $toName = $item.TName
    $body = @"
──── 桥接任务派发（agent-send 通道）────
task-id=$tid
描述：$cleanDesc
请执行该任务，完成后用以下命令回报结果：
$NodeExe "$BridgeServerJs" result $tid "<结果摘要>"
回报后 inbox 状态不用你改——看门狗会按 task-log 对账闭环。
若任务需要用户决策，用 orca agent send $TargetCodexRaw 回复派发方（Codex）说明情况，或直接在会话里问用户；不要替用户编造结果。
"@
    $out = ''
    # P5 修复：orchestration send 在计划任务裸上下文没有发信人身份可推断，
    # 改用 agent send 直发聊天——实测裸上下文可用（ok:true accepted）。
    try { $out = (& $OrcaExe agent send $targetRaw $body --json 2>&1 | Out-String) }
    catch { $out = $_.Exception.Message }
    $ok = $false
    try { $oj = $out | ConvertFrom-Json; if ($oj.ok) { $ok = $true } } catch {}
    if ($ok) {
        $reg.ids | Add-Member -NotePropertyName $tid -NotePropertyValue ([pscustomobject]@{ at = (Get-Date -Format s); to = $toName }) -Force
        Write-WdLog ('DISPATCH ' + $tid + ' -> ' + $toName + ' : ' + $cleanDesc)
        $dispatched++
    } else {
        $flat = ($out -replace '\s+', ' ')
        if ($flat.Length -gt 200) { $flat = $flat.Substring(0, 200) }
        Write-WdLog ('ERROR 发送失败（下轮重试） ' + $tid + ' :: ' + $flat)
    }
}
# ---- 2. 对账：result 已回报但 inbox 仍 pending ----
# (reportedIds 已在段0算好；$inboxChanged 已在 1a 取消段声明)
foreach ($t in @($inbox.tasks)) {
    if ($t.status -ne 'pending') { continue }
    $tid = [string]$t.id
    if (-not $reg.ids.PSObject.Properties[$tid]) { continue }
    if ($reportedIds -contains $tid) {
        $t.status = 'done'
        $t | Add-Member -NotePropertyName 'resolution' -NotePropertyValue 'watchdog 对账：result 已回报（task-log）' -Force
        $inboxChanged = $true
        Write-WdLog ('RECONCILE ' + $tid + ' -> done')
    }
}
if ($inboxChanged) {
    try { [System.IO.File]::WriteAllText($InboxFile, ($inbox | ConvertTo-Json -Depth 10), $NoBom) }
    catch { Write-WdLog ('ERROR inbox 写回失败: ' + $_.Exception.Message) }
}

# ---- 3. 保存登记表 ----
if ($dispatched -gt 0) {
    try { [System.IO.File]::WriteAllText($RegFile, ($reg | ConvertTo-Json -Depth 10), $NoBom) }
    catch { Write-WdLog ('ERROR 登记表写回失败: ' + $_.Exception.Message); exit 1 }
}
exit 0
