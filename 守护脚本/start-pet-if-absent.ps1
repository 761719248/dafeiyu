<#
.SYNOPSIS
    桌宠开机自启包装器（T-A，作者 Claude）

.DESCRIPTION
    由计划任务「大肥鱼桌宠自启」在登录时（延迟 60 秒）调用。
    前置检查 standalone 是否已在跑（Win32_Process 命令行匹配 standalone.js，
    或 127.0.0.1:3080 在监听）：
      在跑 → 静默 exit 0；
      没跑 → 调用 E:\dsh-home\启动大肥鱼桌宠.cmd（可见窗口，与手动启动同效）。
    cmd 本体不改。日志：守护脚本\start-pet.log（只在拉起/异常时写一行）。

.NOTES
    PowerShell 5.1 兼容；UTF-8 with BOM。退出码恒 0。
#>
$ErrorActionPreference = 'Continue'
$LogFile   = 'E:\dsh-home\守护脚本\start-pet.log'
$LaunchCmd = 'E:\dsh-home\启动大肥鱼桌宠.cmd'

function Write-PetLog {
    param([string]$Msg)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch {}
}

# ---- 前置检查：进程或端口，任一命中即视为在跑 ----
$running = $false
try {
    $procs = @(Get-CimInstance Win32_Process -ErrorAction Stop |
               Where-Object { [string]$_.CommandLine -match 'standalone\.js' })
    if ($procs.Count -gt 0) { $running = $true }
} catch {}
if (-not $running) {
    try {
        $conns = @(Get-NetTCPConnection -LocalPort 3080 -State Listen -ErrorAction Stop)
        if ($conns.Count -gt 0) { $running = $true }
    } catch {}
}
if ($running) { exit 0 }

# ---- 没在跑：经启动 cmd 拉起（可见窗口）----
if (-not (Test-Path -LiteralPath $LaunchCmd)) {
    Write-PetLog ('ERROR 启动脚本不存在：' + $LaunchCmd)
    exit 0
}
try {
    Start-Process -FilePath $LaunchCmd
    Write-PetLog 'standalone 未在跑，已经 启动大肥鱼桌宠.cmd 拉起'
} catch {
    Write-PetLog ('ERROR 拉起失败：' + $_.Exception.Message)
}
exit 0