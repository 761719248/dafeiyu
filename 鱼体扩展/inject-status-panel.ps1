<#
.SYNOPSIS
    活体面板·状态摘要注入器（P2，作者 Claude）

.DESCRIPTION
    读 state\agents-status.json，生成一行代理状态摘要，经 bridge-server.js 的
    result 通道（合成 id status-panel-<ts>）注入鱼记忆——复用 monitor 的注入
    逻辑，不直写 memory.json。
    自节流（变化触发）：摘要与 state\panel-last.json 记录的上次相同、或距上次
    注入不足 -MinIntervalSec 秒（默认 1800）时静默跳过；不发心跳。
    因此 ensure-bridge 步3挂点（5 分钟）与独立 30 分钟计划任务并存不会双注入。
    -Force 跳过变化与间隔检查，强制注入（手动验证用）。
    写盘仅限 鱼体扩展\state\ 与 logs\；JSON 一律无 BOM UTF8。

.NOTES
    PowerShell 5.1 兼容；本文件须保持 UTF-8 with BOM。退出码恒 0（跳过/失败
    均记日志，告警语义留给上层计划任务看日志）。
#>
[CmdletBinding()]
param(
    [switch]$Force,
    [int]$MinIntervalSec = 1800
)
$ErrorActionPreference = 'Continue'

$ExtDir    = 'E:\dsh-home\鱼体扩展'
$StateDir  = Join-Path $ExtDir 'state'
$StatusFile = Join-Path $StateDir 'agents-status.json'
$LastFile   = Join-Path $StateDir 'panel-last.json'
$LogFile    = Join-Path $ExtDir 'logs\inject-status-panel.log'
$NodeExe    = 'C:\Users\Administrator\.workbuddy\binaries\node\versions\22.23.4-6\node.exe'
$BridgeJs   = 'E:\dsh-home\.dsh\dsh-pet\bridge\bridge-server.js'

function Write-PanelLog {
    param([string]$Msg)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    Write-Output $line
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch {}
}

function Read-JsonFile {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return $null }
        return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch { return $null }
}

# 1) 读状态文件
if (-not (Test-Path -LiteralPath $StatusFile)) {
    Write-PanelLog 'WARN agents-status.json 不存在，跳过本轮'
    exit 0
}
$status = Read-JsonFile $StatusFile
if ($null -eq $status -or $null -eq $status.agents) {
    Write-PanelLog 'WARN agents-status.json 解析失败或缺 agents 字段，跳过本轮'
    exit 0
}

# 2) 生成一行摘要（代理名排序，输出稳定）
$parts = @()
foreach ($name in ($status.agents.PSObject.Properties.Name | Sort-Object)) {
    $a = $status.agents.$name
    if ($null -eq $a) { continue }
    $tsStr = ''
    if ($a.ts) {
        try { $tsStr = '(' + ([datetimeoffset]::FromUnixTimeMilliseconds([long]$a.ts)).LocalDateTime.ToString('HH:mm') + ')' } catch { $tsStr = '' }
    }
    $parts += ($name + '=' + [string]$a.state + ' ' + [string]$a.detail + $tsStr)
}
if ($parts.Count -eq 0) {
    Write-PanelLog 'WARN agents 无有效行，跳过本轮'
    exit 0
}
$summary = '代理状态面板：' + ($parts -join '；')

# 3) 自节流：未变化或距上次注入不足间隔则静默跳过
$last  = Read-JsonFile $LastFile
$nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
if (-not $Force -and $null -ne $last) {
    if ($last.summary -eq $summary) { exit 0 }
    if ($last.ts -and (($nowMs - [long]$last.ts) -lt ($MinIntervalSec * 1000))) { exit 0 }
}

# 4) 经 bridge-server.js result 通道注入
$taskId = 'status-panel-' + $nowMs
$out = @()
$code = -1
try {
    $out  = @(& $NodeExe $BridgeJs result $taskId $summary 2>&1)
    $code = $LASTEXITCODE
} catch {
    Write-PanelLog ('ERROR bridge 调用异常：' + $_.Exception.Message)
    exit 0
}
if ($code -eq 0) {
    Write-PanelLog ('已注入 ' + $taskId + ' | ' + $summary)
    try {
        if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
        $obj = [ordered]@{ ts = $nowMs; taskId = $taskId; summary = $summary }
        [System.IO.File]::WriteAllText($LastFile, ($obj | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-PanelLog ('ERROR panel-last 写入失败：' + $_.Exception.Message)
    }
} else {
    Write-PanelLog ('ERROR bridge-server.js 返回 ' + $code + '：' + ($out -join ' '))
}
exit 0