<#
.SYNOPSIS
    大肥鱼桌宠每日守护脚本（三智能体协作 M2 交付物，作者 Claude）

.DESCRIPTION
    四种模式，可组合：
      -Check（默认，无参数即此模式）：纯文本体检报告。
        a. 存活检查：standalone-runtime.json 的 pid + standalone.js 进程 + 端口 3080/60510 监听 + electron helper 进程
        b. 当日备份：以 桌宠记忆备份\<yyyy-MM-dd> 目录存在为准（E 盘侧与文档侧双查；04:00 前跑属正常等待，报 WARN 不报 FAIL）
        c. node 路径：校验启动脚本写死的 workbuddy node 22.23.4-6 路径
        d. 只读报告项：tmp\ 体积（只报不清）、桥接状态（进程 + inbox/outbox 陈旧情况，只报不清）
        e. AI 代理可达性：TCP 探测 100.108.35.88:8081（3 秒超时），不可达报 WARN（聊天与碎碎念可能失效，查 Tailscale 内网）
      -Backup：调用既有 backup-pet-memory.ps1 一键手动备份，并复核当日目录落点。
      -CleanupTmp：清理 tmp\ 下超过 -KeepDays 天（默认 7）的旧项目；先列出将删内容再删，占用中的自动跳过。
      -Restart：一键重启桌宠（停旧实例与 helper → 经启动脚本拉起 → 等新实例就绪 → 报告新旧 pid）。
    只读为主；除 守护脚本\ 外不新增文件；不动 .dsh\、corepack\、electron-cache\、桌宠记忆备份\；
    tmp\ 仅在 -CleanupTmp 开启时动。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File "E:\dsh-home\守护脚本\dsh-pet-guard.ps1"
    powershell -NoProfile -ExecutionPolicy Bypass -File "E:\dsh-home\守护脚本\dsh-pet-guard.ps1" -Backup
    powershell -NoProfile -ExecutionPolicy Bypass -File "E:\dsh-home\守护脚本\dsh-pet-guard.ps1" -Check -CleanupTmp

.NOTES
    兼容 Windows PowerShell 5.1。退出码：0=无 FAIL，1=有 FAIL（可被计划任务/监控读取）。
    文件须以 UTF-8 with BOM 保存，否则 PowerShell 5.1 会把中文读乱。
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Backup,
    [switch]$CleanupTmp,
    [int]$KeepDays = 7,
    [switch]$Restart
)

$ErrorActionPreference = 'Continue'
$ProgressPreference = 'SilentlyContinue'

# ========== 路径常量 ==========
$DshHome        = 'E:\dsh-home'
$RuntimeJson    = 'E:\dsh-home\.dsh\profiles\web\node_modules\dsh-pet\data\standalone-runtime.json'
$BackupRootE    = 'E:\dsh-home\桌宠记忆备份'
$BackupRootDocs = 'C:\Users\Administrator\Documents\桌宠记忆备份'
$BackupScript   = 'C:\Users\Administrator\Documents\桌宠记忆备份\backup-pet-memory.ps1'
$NodeExe        = 'C:\Users\Administrator\.workbuddy\binaries\node\versions\22.23.4-6\node.exe'
$NodeVersionsDir = 'C:\Users\Administrator\.workbuddy\binaries\node\versions'
$TmpDir         = 'E:\dsh-home\tmp'
$BridgeDir      = 'E:\dsh-home\.dsh\dsh-pet\bridge'
$PortStandalone = 3080
$PortHelper     = 60510

# ========== 计数与输出 ==========
$script:OkCount = 0
$script:WarnCount = 0
$script:FailCount = 0

function Report-Line {
    param([string]$Level, [string]$Item, [string]$Detail)
    if ($Level -eq 'OK')   { $script:OkCount++ }
    elseif ($Level -eq 'WARN') { $script:WarnCount++ }
    elseif ($Level -eq 'FAIL') { $script:FailCount++ }
    Write-Output ('[{0}] {1}：{2}' -f $Level, $Item, $Detail)
}

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N1} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Get-ItemSize {
    param($Item)
    if ($Item.PSIsContainer) {
        $m = Get-ChildItem -LiteralPath $Item.FullName -Recurse -Force -File -ErrorAction SilentlyContinue |
             Measure-Object -Property Length -Sum
        if ($m.Sum) { return [double]$m.Sum } else { return 0.0 }
    }
    return [double]$Item.Length
}

function Get-WmiProcess {
    param([string]$Filter)
    try {
        if ($Filter) { return @(Get-CimInstance Win32_Process -Filter $Filter -ErrorAction Stop) }
        return @(Get-CimInstance Win32_Process -ErrorAction Stop)
    } catch { return @() }
}

function Get-ListeningPortsOf {
    param([int]$ProcId)
    try {
        return @(Get-NetTCPConnection -State Listen -OwningProcess $ProcId -ErrorAction Stop |
                 ForEach-Object { $_.LocalPort } | Select-Object -Unique)
    } catch { return @() }
}

function Test-PortListening {
    param([int]$Port)
    try {
        return @(Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction Stop)
    } catch { return @() }
}

# ========== 检查项 ==========

function Test-Liveness {
    # --- 运行记录 ---
    if (-not (Test-Path -LiteralPath $RuntimeJson)) {
        Report-Line 'FAIL' '存活-运行记录' "找不到 standalone-runtime.json（$RuntimeJson）"
        return
    }
    $rt = $null
    try { $rt = Get-Content -LiteralPath $RuntimeJson -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $rt = $null }
    if ($null -eq $rt -or $null -eq $rt.pid -or -not ([string]$rt.pid -match '^\d+$')) {
        Report-Line 'FAIL' '存活-运行记录' 'standalone-runtime.json 缺失或无法解析 pid 字段'
        return
    }
    $rtPid = [int]$rt.pid

    # --- standalone 主进程（记录 pid 为准，另做全进程扫描兜底）---
    $proc = @(Get-WmiProcess "ProcessId=$rtPid")
    $cmdline = ''
    if ($proc.Count -gt 0) { $cmdline = [string]$proc[0].CommandLine }
    $standaloneRunning = ($cmdline -match 'standalone\.js')
    $altInstances = @(Get-WmiProcess "Name='node.exe'" |
                      Where-Object { [string]$_.CommandLine -match 'standalone\.js' })

    if ($standaloneRunning) {
        Report-Line 'OK' '存活-主进程' "standalone.js 在跑（PID $rtPid，命令行匹配 standalone.js）"
    } elseif ($altInstances.Count -gt 0) {
        Report-Line 'WARN' '存活-主进程' "记录 PID $rtPid 不符（可能 pid 复用），但发现另一 standalone.js 实例 PID $($altInstances[0].ProcessId)"
    } elseif ($proc.Count -gt 0) {
        Report-Line 'FAIL' '存活-主进程' "PID $rtPid 存在但命令行不含 standalone.js，且无其他实例"
    } else {
        Report-Line 'FAIL' '存活-主进程' "PID $rtPid 不在运行，且无其他 standalone.js 实例（桌宠已停）"
    }

    # --- electron helper 进程及其实际监听端口 ---
    $helpers = @(Get-WmiProcess "Name='electron.exe'" |
                  Where-Object { [string]$_.CommandLine -match 'electron-helper' })
    $helperPid = $null
    $helperPorts = @()
    if ($helpers.Count -gt 0) {
        # 优先选有监听端口的 helper 进程（避免抓到 GPU/network 子进程）
        foreach ($h in $helpers) {
            $hp = @(Get-ListeningPortsOf ([int]$h.ProcessId))
            if ($hp.Count -gt 0) { $helperPid = [int]$h.ProcessId; $helperPorts = $hp; break }
        }
        if ($null -eq $helperPid) {
            $helperPid = [int]$helpers[0].ProcessId
            $helperPorts = @(Get-ListeningPortsOf $helperPid)
        }
    }
    if ($null -ne $helperPid) {
        if ($helperPorts -contains $PortHelper) {
            Report-Line 'OK' '存活-helper进程' "electron helper 在跑（PID $helperPid，监听端口 $($helperPorts -join ', ')）"
        } else {
            Report-Line 'WARN' '存活-helper进程' "electron helper 在跑（PID $helperPid），但未监听 $PortHelper；实际端口：$($helperPorts -join ', ')"
        }
    } else {
        Report-Line 'FAIL' '存活-helper进程' 'electron helper（electron-helper\main.js）进程未找到'
    }

    # --- 端口 3080 ---
    $c1 = @(Test-PortListening $PortStandalone)
    if ($c1.Count -gt 0) {
        Report-Line 'OK' '存活-端口3080' "127.0.0.1:$PortStandalone 监听中（PID $(@($c1)[0].OwningProcess)）"
    } else {
        Report-Line 'FAIL' '存活-端口3080' "$PortStandalone 未监听（standalone 服务未起或刚退出）"
    }

    # --- 端口 60510 ---
    $c2 = @(Test-PortListening $PortHelper)
    if ($c2.Count -gt 0) {
        Report-Line 'OK' '存活-端口60510' "127.0.0.1:$PortHelper 监听中（PID $(@($c2)[0].OwningProcess)）"
    } else {
        if ($null -ne $helperPid -and $helperPorts.Count -gt 0) {
            # helper 活着且有监听端口：60510 非固定端口（实测每次启动会变），降为 WARN 避免误报
            Report-Line 'WARN' '存活-端口60510' "$PortHelper 未监听；helper 实际监听端口：$($helperPorts -join ', ')（端口每次启动会变，helper 健康，视为正常）"
        } else {
            Report-Line 'FAIL' '存活-端口60510' "$PortHelper 未监听（helper 未运行或无监听端口）"
        }
    }
}

function Test-DailyBackup {
    $today = Get-Date -Format 'yyyy-MM-dd'
    $yest  = (Get-Date).AddDays(-1).ToString('yyyy-MM-dd')
    $dirE  = Join-Path $BackupRootE $today
    $dirD  = Join-Path $BackupRootDocs $today
    $eOk = Test-Path -LiteralPath $dirE
    $dOk = Test-Path -LiteralPath $dirD

    if ($eOk -and $dOk) {
        Report-Line 'OK' '当日备份' "E 盘侧与文档侧均已生成 $today 备份目录"
        return
    }
    if ($eOk -or $dOk) {
        $missing = @()
        if (-not $eOk) { $missing += 'E盘侧' }
        if (-not $dOk) { $missing += '文档侧' }
        Report-Line 'WARN' '当日备份' "仅单侧生成 $today 备份目录（缺 $($missing -join '、')）"
        return
    }
    # 两侧都没有今日目录：区分"未到 04:00 备份时间"与"任务真失败"
    $yestE = Test-Path -LiteralPath (Join-Path $BackupRootE $yest)
    $yestD = Test-Path -LiteralPath (Join-Path $BackupRootDocs $yest)
    if ((Get-Date).Hour -lt 4 -and ($yestE -or $yestD)) {
        Report-Line 'WARN' '当日备份' "今日 $today 备份未生成，但计划任务 04:00 未到点；昨日备份在"
        return
    }
    $msg = "两侧均无 $today 备份目录"
    if ($yestE -or $yestD) { $msg += '；昨日备份在，04:00 计划任务可能没跑成功' }
    Report-Line 'FAIL' '当日备份' $msg
}

function Test-NodePath {
    if (Test-Path -LiteralPath $NodeExe) {
        Report-Line 'OK' 'node路径' "$NodeExe 存在"
        return
    }
    $detail = "启动脚本引用的 node 不存在：$NodeExe"
    $sibs = @()
    if (Test-Path -LiteralPath $NodeVersionsDir) {
        try { $sibs = @(Get-ChildItem -LiteralPath $NodeVersionsDir -Directory -ErrorAction Stop | ForEach-Object { $_.Name }) } catch { $sibs = @() }
    }
    if ($sibs.Count -gt 0) { $detail += "；versions 目录现有版本：$($sibs -join ', ')" }
    Report-Line 'FAIL' 'node路径' $detail
}

function Test-TmpSize {
    if (-not (Test-Path -LiteralPath $TmpDir)) {
        Report-Line 'WARN' 'tmp体积' "目录不存在：$TmpDir"
        return
    }
    $files = @(Get-ChildItem -LiteralPath $TmpDir -Recurse -Force -File -ErrorAction SilentlyContinue)
    $sum = 0.0
    foreach ($f in $files) { $sum += [double]$f.Length }
    $detail = "当前 $(Format-Size $sum)（$($files.Count) 个文件）"
    if ($sum -ge 1GB) {
        Report-Line 'WARN' 'tmp体积' "$detail，已达 1GB，建议 -CleanupTmp 清理"
    } else {
        Report-Line 'OK' 'tmp体积' "$detail；需要清理时加 -CleanupTmp（默认保留 $KeepDays 天）"
    }
}

function Test-Bridge {
    # --- 桥接进程 ---
    $bridgeProcs = @(Get-WmiProcess '' |
                     Where-Object { [string]$_.CommandLine -match 'dsh-pet\\bridge\\(monitor|bridge-server)\.js' })
    if ($bridgeProcs.Count -gt 0) {
        $desc = @($bridgeProcs | ForEach-Object { "$($_.Name) PID $($_.ProcessId)" }) -join ', '
        Report-Line 'OK' '桥接进程' "在运行：$desc"
    } else {
        Report-Line 'OK' '桥接进程' '未运行（按需服务，属正常状态）'
    }

    # --- inbox / outbox / task-log 状态文件 ---
    $inboxPath   = Join-Path $BridgeDir 'task-inbox.json'
    $outboxPath  = Join-Path $BridgeDir 'task-outbox.json'
    $logPath     = Join-Path $BridgeDir 'task-log.jsonl'
    $pendingIds = @()
    if (Test-Path -LiteralPath $inboxPath) {
        $inbox = $null
        try { $inbox = Get-Content -LiteralPath $inboxPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $inbox = $null }
        if ($inbox -and $inbox.tasks) {
            $pendingIds = @($inbox.tasks | Where-Object { $_.status -eq 'pending' } | ForEach-Object { $_.id })
        }
    }
    $reportedIds = @()
    if (Test-Path -LiteralPath $logPath) {
        foreach ($line in @(Get-Content -LiteralPath $logPath -Encoding UTF8)) {
            if (-not $line.Trim()) { continue }
            $entry = $null
            try { $entry = $line | ConvertFrom-Json } catch { $entry = $null }
            if ($entry -and $entry.type -eq 'result-reported' -and $entry.taskId) { $reportedIds += [string]$entry.taskId }
        }
    }
    $outboxCount = 0
    if (Test-Path -LiteralPath $outboxPath) {
        $outbox = $null
        try { $outbox = Get-Content -LiteralPath $outboxPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $outbox = $null }
        if ($outbox -and $outbox.queue) { $outboxCount = @($outbox.queue).Count }
    }

    $staleCount = @($pendingIds | Where-Object { $reportedIds -contains $_ }).Count
    $freshCount = $pendingIds.Count - $staleCount
    if ($pendingIds.Count -eq 0 -and $outboxCount -eq 0) {
        Report-Line 'OK' '桥接状态文件' 'inbox 无 pending，outbox 无积压'
    } else {
        $parts = @()
        if ($pendingIds.Count -gt 0) { $parts += "inbox pending $($pendingIds.Count) 条（陈旧 $staleCount / 待执行 $freshCount）" }
        if ($outboxCount -gt 0)      { $parts += "outbox 积压 $outboxCount 条未消费结果" }
        Report-Line 'WARN' '桥接状态文件' ($parts -join '；')
    }
}

function Test-AiProxy {
    # §6.4 收尾（Codex）：AI 走 Tailscale 内网代理，不可达则聊天/碎碎念失效——只报 WARN 不判 FAIL
    $ip = '100.108.35.88'
    $port = 8081
    $target = "$($ip):$($port)"
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($ip, $port, $null, $null)
        $done = $iar.AsyncWaitHandle.WaitOne(3000)
        if ($done -and $client.Connected) {
            Report-Line 'OK' 'AI代理' "$target 可达（聊天链路正常）"
        } else {
            Report-Line 'WARN' 'AI代理' "$target 不可达——聊天与碎碎念可能失效，请查 Tailscale 内网"
        }
    } catch {
        Report-Line 'WARN' 'AI代理' "$target 探测异常：$($_.Exception.Message)——请查 Tailscale"
    } finally {
        $client.Close()
    }
}

# ========== 操作模式 ==========

function Invoke-ManualBackup {
    if (-not (Test-Path -LiteralPath $BackupScript)) {
        Report-Line 'FAIL' '手动备份' "备份脚本不存在：$BackupScript"
        return
    }
    $out = @()
    $code = -1
    try {
        $out = @(powershell -NoProfile -ExecutionPolicy Bypass -File $BackupScript 2>&1)
        $code = $LASTEXITCODE
    } catch {
        $out = @("调用失败：$($_.Exception.Message)")
        $code = -1
    }
    foreach ($l in $out) { Write-Output ('  | ' + [string]$l) }
    $today = Get-Date -Format 'yyyy-MM-dd'
    if ($code -eq 0) {
        $eOk = Test-Path -LiteralPath (Join-Path $BackupRootE $today)
        $dOk = Test-Path -LiteralPath (Join-Path $BackupRootDocs $today)
        if ($eOk -and $dOk) {
            Report-Line 'OK' '手动备份' "完成（exit 0），双落点 $today 目录已就绪"
        } elseif ($eOk -or $dOk) {
            Report-Line 'WARN' '手动备份' "脚本报告成功，但仅单侧落点有 $today 目录"
        } else {
            Report-Line 'FAIL' '手动备份' "脚本报告成功，但两侧均找不到 $today 目录"
        }
    } else {
        Report-Line 'FAIL' '手动备份' "备份脚本返回 exit $code"
    }
}

function Invoke-CleanupTmp {
    if (-not (Test-Path -LiteralPath $TmpDir)) {
        Report-Line 'WARN' 'tmp清理' "目录不存在：$TmpDir"
        return
    }
    $cutoff = (Get-Date).AddDays(-$KeepDays)
    $cutoffStr = $cutoff.ToString('yyyy-MM-dd HH:mm')
    $items = @(Get-ChildItem -LiteralPath $TmpDir -Force -ErrorAction SilentlyContinue |
               Where-Object { $_.LastWriteTime -lt $cutoff })
    if ($items.Count -eq 0) {
        Report-Line 'OK' 'tmp清理' "无超过 $KeepDays 天的项目（cutoff $cutoffStr）"
        return
    }

    # 先列出将删内容
    Write-Output ('---- -CleanupTmp 将删除以下内容（早于 {0}，保留 {1} 天）----' -f $cutoffStr, $KeepDays)
    foreach ($it in $items) {
        Write-Output ('  将删除：{0}（{1}，{2}）' -f $it.Name, (Format-Size (Get-ItemSize $it)), $it.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
    }
    Write-Output ('---- 共 {0} 项，开始删除 ----' -f $items.Count)

    # 后删除；占用中的跳过
    $deleted = 0; $freed = 0.0; $skipped = 0; $skipNames = @()
    foreach ($it in $items) {
        $sz = Get-ItemSize $it
        try {
            Remove-Item -LiteralPath $it.FullName -Recurse -Force -ErrorAction Stop
            $deleted++
            $freed += $sz
        } catch {
            $skipped++
            $skipNames += $it.Name
            Write-Output ('  跳过（占用中）：{0}' -f $it.Name)
        }
    }
    $detail = "删除 $deleted 项，释放 $(Format-Size $freed)"
    if ($skipped -gt 0) { $detail += "；跳过 $skipped 项" }
    if ($deleted -eq 0 -and $items.Count -gt 0) {
        Report-Line 'WARN' 'tmp清理' "$detail（全部被占用）"
    } else {
        Report-Line 'OK' 'tmp清理' $detail
    }
}

function Invoke-RestartPet {
    $LaunchCmd = 'E:\dsh-home\启动大肥鱼桌宠.cmd'
    $rt = $null
    if (Test-Path -LiteralPath $RuntimeJson) {
        try { $rt = Get-Content -LiteralPath $RuntimeJson -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $rt = $null }
    }
    $oldPid = 0
    if ($rt -and $rt.pid -and ([string]$rt.pid -match '^\d+$')) { $oldPid = [int]$rt.pid }
    $helperProcs = @(Get-WmiProcess "Name='electron.exe'" | Where-Object { $_.CommandLine -match 'electron-helper' })
    Write-Output ('---- -Restart: old pid {0}, helper {1} process(es) ----' -f $oldPid, $helperProcs.Count)
    $targets = @()
    if ($oldPid -gt 0) { $targets += $oldPid }
    $targets += @($helperProcs | ForEach-Object { [int]$_.ProcessId })
    foreach ($targetPid in @($targets | Select-Object -Unique)) {
        try { Stop-Process -Id $targetPid -Force -ErrorAction Stop; Write-Output ('  stopped: pid {0}' -f $targetPid) }
        catch { Write-Output ('  skip: pid {0}' -f $targetPid) }
    }
    $waited = 0
    while (@(Test-PortListening $PortStandalone).Count -gt 0 -and $waited -lt 15) { Start-Sleep -Seconds 1; $waited++ }
    if (-not (Test-Path -LiteralPath $LaunchCmd)) {
        Report-Line 'FAIL' '一键重启' "startup script missing: $LaunchCmd"
        return
    }
    Start-Process -FilePath $LaunchCmd -WindowStyle Hidden
    Write-Output '  launched: 启动大肥鱼桌宠.cmd (hidden window)'
    $deadline = (Get-Date).AddSeconds(60)
    $newPid = 0
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 2
        $rt2 = $null
        try { $rt2 = Get-Content -LiteralPath $RuntimeJson -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $rt2 = $null }
        if ($rt2 -and $rt2.pid -and ([string]$rt2.pid -match '^\d+$') -and [int]$rt2.pid -ne $oldPid) {
            if (@(Test-PortListening $PortStandalone).Count -gt 0) { $newPid = [int]$rt2.pid; break }
        }
    }
    if ($newPid -eq 0) {
        Report-Line 'FAIL' '一键重启' "no ready new instance within 60s (old pid $oldPid)"
        return
    }
    $hDeadline = (Get-Date).AddSeconds(30)
    $newHelper = @()
    while ((Get-Date) -lt $hDeadline) {
        $newHelper = @(Get-WmiProcess "Name='electron.exe'" | Where-Object { $_.CommandLine -match 'electron-helper' } | Select-Object -First 1)
        if ($newHelper.Count -gt 0) { break }
        Start-Sleep -Seconds 2
    }
    if ($newHelper.Count -gt 0) {
        $hPid = [int]$newHelper[0].ProcessId
        $hPorts = @(Get-ListeningPortsOf $hPid) -join ','
        Report-Line 'OK' '一键重启' "restarted: old pid $oldPid -> new pid $newPid; helper pid $hPid listening ports: $hPorts"
    } else {
        Report-Line 'WARN' '一键重启' "restarted: old pid $oldPid -> new pid $newPid, port 3080 listening; helper process not visible within 30s"
    }
}
# ========== 主流程 ==========
$runCheck  = $Check.IsPresent
$runBackup = $Backup.IsPresent
$runClean  = $CleanupTmp.IsPresent
$runRestart = $Restart.IsPresent
if (-not $runCheck -and -not $runBackup -and -not $runClean) { $runCheck = $true }

Write-Output ('==== dsh-pet 守护体检 ' + (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' ====')

if ($runCheck) {
    Test-Liveness
    Test-DailyBackup
    Test-NodePath
    Test-TmpSize
    Test-Bridge
    Test-AiProxy
}

if ($runBackup) {
    Invoke-ManualBackup
}

if ($runClean) {
    Invoke-CleanupTmp
}

if ($runRestart) {
    Invoke-RestartPet
}

# ========== 汇总与退出码 ==========
$overall = '健康'
if ($script:FailCount -gt 0)      { $overall = '异常（有 FAIL 项，建议处理）' }
elseif ($script:WarnCount -gt 0)  { $overall = '基本健康（有 WARN 提醒）' }
Write-Output ''
Write-Output ('汇总：OK {0} / WARN {1} / FAIL {2} —— {3}' -f $script:OkCount, $script:WarnCount, $script:FailCount, $overall)
if ($script:FailCount -gt 0) { exit 1 } else { exit 0 }