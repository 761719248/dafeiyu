<#
.SYNOPSIS
    任务反馈闭环·结果通知器（P5，作者 Claude，rev2 修复三 bug）

.DESCRIPTION
    盯两处新事件，把结果喂给鱼的官方气泡通道：
    POST /dsh-pet-7340/broadcast?pet=main&surface=any（该路由强制要求 surface 参数）
      1. bridge task-log.jsonl 新增 result-reported → 按 id 前缀组鱼腔文案喂气泡
         reminder-* 用原文（模板已是鱼腔）；status-panel-* 用提示语；
         其他任务用「主人~你交办的任务办好啦：<前110字>……完整版在我脑子里，问我细节呀~」
      2. state\dispatched.json 新增登记（看门狗派发成功）→ 签收气泡
    首轮播种：把已有事件全部标已通知不喂（防启动刷屏）。超 24 小时的事件静默标记不喂。
    每类每轮最多 5 条。鉴权：token 读自 standalone-runtime.json，请求头 x-dsh-pet-token；
    鱼没跑或应答非 ok 则本轮不标记、下轮再试。

    rev2 修复（2026-12-22）：
      a) 本机 PS 上 PSCustomObject 后补属性会抛"找不到属性/不可设置"——状态改为
         局部数组承载、保存时整体构造新对象；
      b) broadcast 路由强制 ?surface=——URL 补 surface=any；
      c) Send-Broadcast 内日志的 Write-Output 会污染函数返回值（if 收到非空数组恒真）——
         调用方改为 Select-Object -Last 1 只取最终返回对象。
    写盘仅限 鱼体扩展\state\notified.json 与 logs\notify-results.log；JSON 无 BOM。

.NOTES
    PowerShell 5.1 兼容；本文件须保持 UTF-8 with BOM。退出码恒 0。
    由 ensure-bridge.ps1 步5挂点每 5 分钟调用。
#>
$ErrorActionPreference = 'Continue'

$ExtDir    = 'E:\dsh-home\鱼体扩展'
$StateDir  = Join-Path $ExtDir 'state'
$LogFile   = Join-Path $ExtDir 'logs\notify-results.log'
$NotifiedFile = Join-Path $StateDir 'notified.json'
$TaskLog   = 'E:\dsh-home\.dsh\dsh-pet\bridge\task-log.jsonl'
$InboxFile = 'E:\dsh-home\.dsh\dsh-pet\bridge\task-inbox.json'
$DispatchedFile = Join-Path $StateDir 'dispatched.json'
$RuntimeJson = 'E:\dsh-home\.dsh\profiles\web\node_modules\dsh-pet\data\standalone-runtime.json'
$BroadcastUrl = 'http://127.0.0.1:3080/dsh-pet-7340/broadcast?pet=main&surface=any'
$NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-NotifyLog {
    param([string]$Msg)
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Msg
    Write-Output $line
    try { Add-Content -LiteralPath $LogFile -Value $line -Encoding UTF8 } catch {}
}

function Read-JsonFile {
    param([string]$Path)
    try {
        if (Test-Path -LiteralPath $Path) {
            return (Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json)
        }
    } catch {}
    return $null
}

function Save-Notified {
    param([bool]$Seeded, $ResList, $DispList)
    try {
        if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
        $obj = [pscustomobject]@{ seeded = $Seeded; results = @($ResList); dispatches = @($DispList) }
        [System.IO.File]::WriteAllText($NotifiedFile, ($obj | ConvertTo-Json -Depth 5), $NoBom)
    } catch { Write-NotifyLog ('ERROR notified.json 写入失败：' + $_.Exception.Message) }
}

function Get-ResultEntries {
    $entries = @()
    if (Test-Path -LiteralPath $TaskLog) {
        foreach ($line in @(Get-Content -LiteralPath $TaskLog -Encoding UTF8)) {
            if (-not $line.Trim()) { continue }
            try { $e = $line | ConvertFrom-Json } catch { continue }
            if ($e.type -eq 'result-reported' -and $e.taskId) { $entries += $e }
        }
    }
    return $entries
}

function Send-Broadcast {
    param([string]$Text, [int]$Duration)
    # 返回 [pscustomobject]@{ ok; why }；内部日志会混入输出流，调用方取 -Last 1
    $rt = Read-JsonFile $RuntimeJson
    if ($null -eq $rt -or -not $rt.token) {
        Write-NotifyLog 'WARN 读不到 token（鱼没跑？），本轮不喂'
        return [pscustomobject]@{ ok = $false; why = 'no-token' }
    }
    try {
        $json = ([ordered]@{ text = $Text; duration = $Duration }) | ConvertTo-Json -Depth 3
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
        $resp = Invoke-RestMethod -Method Post -Uri $BroadcastUrl -Headers @{ 'x-dsh-pet-token' = [string]$rt.token } -ContentType 'application/json' -Body $bytes -TimeoutSec 10
        if ($resp -and $resp.ok -eq $true) { return [pscustomobject]@{ ok = $true; why = '' } }
        $why = ''
        if ($resp) { $why = [string]$resp.reason + ' ' + [string]$resp.message }
        Write-NotifyLog ('WARN broadcast 应答非 ok：' + $why + ' 原始：' + ($resp | ConvertTo-Json -Compress -Depth 3))
        return [pscustomobject]@{ ok = $false; why = $why }
    } catch {
        Write-NotifyLog ('WARN broadcast 失败（鱼没跑或端口未监听）：' + $_.Exception.Message)
        return [pscustomobject]@{ ok = $false; why = 'exception' }
    }
}

if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }

# ---- 读已通知状态（局部数组承载，规避 PSCustomObject 属性后补的坑）----
$notifiedRaw = Read-JsonFile $NotifiedFile
$seededFlag = $false
$resList = @()
$dispList = @()
if ($notifiedRaw) {
    if ($notifiedRaw.seeded) { $seededFlag = $true }
    if ($notifiedRaw.results)    { foreach ($x in @($notifiedRaw.results))    { $resList  += [string]$x } }
    if ($notifiedRaw.dispatches) { foreach ($x in @($notifiedRaw.dispatches)) { $dispList += [string]$x } }
}

$entries = @(Get-ResultEntries)
$dispReg = Read-JsonFile $DispatchedFile
$dispIds = @()
if ($dispReg -and $dispReg.ids) { $dispIds = @($dispReg.ids.PSObject.Properties.Name) }

# ---- 首轮播种 ----
if (-not $seededFlag) {
    foreach ($e in $entries) { $resList += [string]$e.taskId }
    foreach ($d in $dispIds) { $dispList += [string]$d }
    $seededFlag = $true
    Save-Notified $seededFlag $resList $dispList
    Write-NotifyLog ('seeded：results ' + $resList.Count + ' 条、dispatches ' + $dispList.Count + ' 条（首轮静默）')
    exit 0
}

$nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$expireMs = 24 * 3600 * 1000

# ---- 新结果 ----
$fedCount = 0
foreach ($e in $entries) {
    if ($fedCount -ge 5) { break }
    $tid = [string]$e.taskId
    if ($resList -contains $tid) { continue }
    if ($e.ts -and (($nowMs - [long]$e.ts) -gt $expireMs)) {
        $resList += $tid
        Write-NotifyLog ('过期静默标记 ' + $tid)
        continue
    }
    $result = ([string]$e.result) -replace '\s+', ' '
    if ($tid -like 'reminder-*') {
        $text = $result; $dur = 15000
    } elseif ($tid -like 'status-panel-*') {
        $text = '代理状态的最新动态同步好啦，想听细节问我呀~'; $dur = 10000
    } else {
        if ($result.Length -gt 110) {
            $text = '主人~你交办的任务办好啦：' + $result.Substring(0, 110) + '……完整版在我脑子里，问我细节呀~'
        } else {
            $text = '主人~你交办的任务办好啦：' + $result
        }
        $dur = 30000
    }
    $r = Send-Broadcast $text $dur | Select-Object -Last 1
    if ($r -and $r.ok) {
        $resList += $tid
        $fedCount++
        Write-NotifyLog ('已喂气泡 ' + $tid + ' | ' + $text.Substring(0, [Math]::Min(60, $text.Length)))
    }
}

# ---- 新派发签收 ----
$inbox = Read-JsonFile $InboxFile
$dispFed = 0
foreach ($d in $dispIds) {
    if ($dispFed -ge 5) { break }
    if ($dispList -contains $d) { continue }
    $desc = ''
    if ($inbox -and $inbox.tasks) {
        $hit = @($inbox.tasks | Where-Object { [string]$_.id -eq $d })
        if ($hit.Count -gt 0) { $desc = ([string]$hit[0].description -replace '\s+', ' ') }
    }
    if ($desc.Length -gt 24) { $desc = $desc.Substring(0, 24) + '…' }
    if ($desc) { $text = '收到啦~助手正在办「' + $desc + '」，办好好啦来报信~' }
    else       { $text = '收到啦~助手正在办，办好好啦来报信~' }
    $r = Send-Broadcast $text 10000 | Select-Object -Last 1
    if ($r -and $r.ok) {
        $dispList += $d
        $dispFed++
        Write-NotifyLog ('已喂签收气泡 ' + $d)
    }
}

Save-Notified $seededFlag $resList $dispList
exit 0