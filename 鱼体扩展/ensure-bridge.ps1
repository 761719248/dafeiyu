<#
.SYNOPSIS
    大肥鱼桥接保活·单入口脚本（P0，作者 Claude）

.DESCRIPTION
    由计划任务「大肥鱼桥接保活」每 5 分钟与登录时调用，幂等：只补不重。
      步1 monitor 保活：检查 .dsh\dsh-pet\bridge\monitor.js 进程，缺则用可用 node 运行时隐藏拉起
         （优先 workbuddy node 22.23.4-6，回落 MiMo 运行时 node）
      步2 看门狗挂点：若同目录存在 watchdog-dispatch.ps1（Codex P1 交付物）则调用之，
         失败只记日志不影响步1
      步3 面板注入器挂点——同目录存在 inject-status-panel.ps1（P2 交付，带自节流）
    即调用，失败只记日志不影响前面各步
      步4 提醒评估器挂点——同目录存在 evaluate-reminders.ps1（P3 交付，到期项经
         bridge result 通道注入鱼记忆），失败只记日志不影响前面各步
      步5 结果通知器挂点——同目录存在 notify-results.ps1（P5 交付，盯 task-log 与
         dispatched 的新事件、经 broadcast 通道喂鱼气泡），失败只记日志不影响前面各步
      步6 Blender宠物桥挂点——同目录存在 perch-bridge-producer.ps1（Codex 交付，
         提醒与面板事件追加进 perch-bridge.json 供 addon 消费），失败只记日志不影响前面各步
    日志：E:\dsh-home\鱼体扩展\logs\ensure-bridge.log（存活时静默，只在有动作/异常时写）

.NOTES
    PowerShell 5.1 兼容；UTF-8 with BOM。退出码恒 0（保活脚本不因单项失败中断）。
#>
$ErrorActionPreference = 'Continue'

$ExtDir    = 'E:\dsh-home\鱼体扩展'
$LogDir    = Join-Path $ExtDir 'logs'
$LogFile   = Join-Path $LogDir 'ensure-bridge.log'
$MonitorJs = 'E:\dsh-home\.dsh\dsh-pet\bridge\monitor.js'
$WorkbuddyNode = 'C:\Users\Administrator\.workbuddy\binaries\node\versions\22.23.4-6\node.exe'
$MiMoNode      = 'C:\Users\Administrator\AppData\Roaming\Xiaomi MiMo\resources\runtimes\win32-x64\node\node.exe'
$WatchdogPs1   = Join-Path $ExtDir 'watchdog-dispatch.ps1'

if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}

function Write-EnsureLog {
    param([string]$Msg)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    Write-Output $line
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch {}
}

# ========== 步1：monitor 保活 ==========
if (-not (Test-Path -LiteralPath $MonitorJs)) {
    Write-EnsureLog 'WARN monitor.js 不存在，跳过本轮'
} else {
    $running = @()
    try {
        $running = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            ([string]$_.CommandLine -match 'monitor\.js') -and ([string]$_.CommandLine -match 'bridge')
        })
    } catch { Write-EnsureLog ('ERROR 进程扫描失败：' + $_.Exception.Message) }

    if ($running.Count -eq 0) {
        $node = $null
        if (Test-Path -LiteralPath $WorkbuddyNode) { $node = $WorkbuddyNode }
        elseif (Test-Path -LiteralPath $MiMoNode)  { $node = $MiMoNode }
        if ($node) {
            try {
                Start-Process -FilePath $node -ArgumentList ('"{0}"' -f $MonitorJs) -WindowStyle Hidden
                Write-EnsureLog ('monitor.js 未在运行，已用 ' + $node + ' 隐藏补起')
            } catch {
                Write-EnsureLog ('ERROR monitor 拉起失败：' + $_.Exception.Message)
            }
        } else {
            Write-EnsureLog 'ERROR 无可用 node 运行时（workbuddy 与 MiMo 路径均缺失）'
        }
    }
    # 存活时静默，避免 5 分钟一条刷爆日志
}

# ========== 步2：看门狗挂点（Codex P1 交付 watchdog-dispatch.ps1 后自动生效） ==========
if (Test-Path -LiteralPath $WatchdogPs1) {
    try {
        & $WatchdogPs1
    } catch {
        Write-EnsureLog ('ERROR 看门狗执行失败：' + $_.Exception.Message)
    }
}

# ========== 步3：活体面板挂点（P2 交付 inject-status-panel.ps1，带自节流） ==========
$PanelPs1 = Join-Path $ExtDir 'inject-status-panel.ps1'
if (Test-Path -LiteralPath $PanelPs1) {
    try {
        & $PanelPs1
    } catch {
        Write-EnsureLog ('ERROR 面板注入器执行失败：' + $_.Exception.Message)
    }
}

# ========== 步4：生活管家挂点（P3 交付 evaluate-reminders.ps1，到期判定自带） ==========
$RemPs1 = Join-Path $ExtDir 'evaluate-reminders.ps1'
if (Test-Path -LiteralPath $RemPs1) {
    try {
        & $RemPs1
    } catch {
        Write-EnsureLog ('ERROR 提醒评估器执行失败：' + $_.Exception.Message)
    }
}

# ========== 步5：结果通知器挂点（P5 交付 notify-results.ps1，新事件喂鱼气泡） ==========
$NotifyPs1 = Join-Path $ExtDir 'notify-results.ps1'
if (Test-Path -LiteralPath $NotifyPs1) {
    try {
        & $NotifyPs1
    } catch {
        Write-EnsureLog ('ERROR 结果通知器执行失败：' + $_.Exception.Message)
    }
}

# ========== 步6：Blender宠物桥挂点（Codex 交付 perch-bridge-producer.ps1，台词队列生产者） ==========
$PerchPs1 = Join-Path $ExtDir 'perch-bridge-producer.ps1'
if (Test-Path -LiteralPath $PerchPs1) {
    try {
        & $PerchPs1
    } catch {
        Write-EnsureLog ('ERROR 宠物桥生产者执行失败：' + $_.Exception.Message)
    }
}
exit 0