<#
.SYNOPSIS
    桥接看门狗·派发脚本（P1，作者 Codex）
.DESCRIPTION
    由 ensure-bridge.ps1 步2 每 5 分钟调用（同目录挂点）。职责：
      1. 扫 bridge inbox 的新 pending 任务 → orca agent send 派给执行体
         （默认 claude；描述前缀 [target:codex] 可改派 codex；每轮最多派 3 条。
         P5 起用 agent send：orchestration send 在计划任务裸上下文无发信人身份可用）
      2. 幂等：state\dispatched.json 登记已派任务；发送失败不登记，下轮重试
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
# ---- 1. 派发新 pending 任务 ----
$pending = @($inbox.tasks | Where-Object { $_.status -eq 'pending' })
$dispatched = 0
foreach ($t in $pending) {
    if ($dispatched -ge 3) { break }
    $tid = [string]$t.id
    if ($reg.ids.PSObject.Properties[$tid]) { continue }
    if ($reportedIds -contains $tid) { continue }  # 已回报的留给对账段标 done，不重复派发
    $desc = [string]$t.description
    $targetRaw = $TargetClaudeRaw
    $toName = 'claude'
    $cleanDesc = $desc
    if ($desc -match '^\[target:(claude|codex)\]\s*') {
        if ($Matches[1] -eq 'codex') { $targetRaw = $TargetCodexRaw; $toName = 'codex' }
        $cleanDesc = ($desc -replace '^\[target:(claude|codex)\]\s*', '')
    }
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
    # P5 修复：orchestration send 在计划任务裸上下文没有发信人身份可推断
    # （chat 身份只由自带环境提供，--from 命名 chat 被拒：session_caller_chat_not_declarable），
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
# (reportedIds 已在段0算好)
$inboxChanged = $false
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
