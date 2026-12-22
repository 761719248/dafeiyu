<#
.SYNOPSIS
    生活管家·提醒评估器（P3，作者 Claude）

.DESCRIPTION
    读 rules\reminders.json（数组 {id,kind,when,template,enabled}），对照
    state\reminders-last.json 判定到期项，经 bridge result 通道（合成 id
    reminder-<id>-<ts>）注入鱼记忆，然后回写 last。无到期项静默。
    when 语义：
      birthday=MM-DD           每年该日一条（按日去重）
      time=HH:mm               每日过点一条，支持当日补发（按日去重）
      interval=HH:mm-HH:mm/N   窗口内每 N 分钟一条；窗口开启首条即发（按间隔去重）
      guard=HH:mm              每日过点一条；子进程跑 dsh-pet-guard.ps1 -Check，
                               解析"汇总："行与退出码代入 template 的 {guard-summary}
      sleep-control=HH:mm      每日过点；调 POST /sleep 或 /wake（?pet=main，带 token），
                               action 字段取 sleep|wake；路由成功才记去重，不经记忆注入
      task-digest=HH:mm        每日过点；生成任务台账（inbox 状态统计＋排队明细＋
                               最近 5 条结果）代入 template 的 {digest}，照常注入记忆
      weather=HH:mm            每日过点一条（按日去重）；Open-Meteo 免 key 取当日天气
                               （默认广州 23.1291/113.2644，规则可用 lat/lon 字段覆盖），
                               代入 template 的 {weather}/{rain-prob}/{advice}；当日结果
                               缓存 state\weather-cache.json（90 分钟内复用），取数失败
                               或 15 分钟节流内不记去重、下轮重试
      weekly-digest=HH:mm      每周指定日过点一条（按日去重）；规则 day 字段 0-6
                               （0=周日..6=周六，缺省 0）；生成周报（本周任务统计、
                               结果回报数、代理派发次数、日备/周备健康、下周节假日
                               预告）代入 {digest}，照常注入记忆
      holiday=HH:mm            每日过点检查（按日去重）；读 rules\calendar.json 节假日表
                               （isOffDay=true 法定假日 / false 调休上班日）＋寿星通式
                               算节气：命中假日/调休/节气则脚本文案注入，未命中静默且
                               不记去重（下轮再查）；calendar 缺当前年份或超 45 天未更新
                               时自动刷新（6 小时节流，jsdelivr 主 raw 备）；本类型
                               无需 template，文案由脚本合成
    -Force：忽略到期判定注入全部 enabled 规则，但不回写 last（测试不占名额）。
    由 ensure-bridge.ps1 步4挂点每 5 分钟调用；写盘仅限 鱼体扩展\state\、logs\ 与
    rules\calendar.json（holiday 自动刷新时）。
    JSON 一律无 BOM UTF8（monitor.js 的 JSON.parse 怕 BOM）。

.NOTES
    PowerShell 5.1 兼容；本文件须保持 UTF-8 with BOM。退出码恒 0。
#>
[CmdletBinding()]
param(
    [switch]$Force
)
$ErrorActionPreference = 'Continue'

$ExtDir    = 'E:\dsh-home\鱼体扩展'
$RulesFile = Join-Path $ExtDir 'rules\reminders.json'
$StateDir  = Join-Path $ExtDir 'state'
$LastFile  = Join-Path $StateDir 'reminders-last.json'
$LogFile   = Join-Path $ExtDir 'logs\evaluate-reminders.log'
$GuardPs1  = 'E:\dsh-home\守护脚本\dsh-pet-guard.ps1'
$NodeExe   = 'C:\Users\Administrator\.workbuddy\binaries\node\versions\22.23.4-6\node.exe'
$BridgeJs  = 'E:\dsh-home\.dsh\dsh-pet\bridge\bridge-server.js'
$CalendarFile    = Join-Path $ExtDir 'rules\calendar.json'
$WeatherCacheFile = Join-Path $StateDir 'weather-cache.json'
$CalRefreshFile   = Join-Path $StateDir 'calendar-refresh.json'
$TaskInboxFile = 'E:\dsh-home\.dsh\dsh-pet\bridge\task-inbox.json'
$TaskLogFile   = 'E:\dsh-home\.dsh\dsh-pet\bridge\task-log.jsonl'
$BackupRoot    = 'E:\dsh-home\桌宠记忆备份'

# 寿星通式节气表（21 世纪 C 值）。判定：day = int(Y*0.2422 + C) - L，
# Y=年份后两位；m<=6 时 L=int(Y/4)，m>=7 时 L=int((Y-1)/4)。
$solarTerms = @(
    @{ n = '小寒'; m = 1;  c = 5.4055 }, @{ n = '大寒'; m = 1;  c = 20.12 },
    @{ n = '立春'; m = 2;  c = 3.87 },   @{ n = '雨水'; m = 2;  c = 18.73 },
    @{ n = '惊蛰'; m = 3;  c = 5.63 },   @{ n = '春分'; m = 3;  c = 20.646 },
    @{ n = '清明'; m = 4;  c = 4.81 },   @{ n = '谷雨'; m = 4;  c = 20.1 },
    @{ n = '立夏'; m = 5;  c = 5.52 },   @{ n = '小满'; m = 5;  c = 21.04 },
    @{ n = '芒种'; m = 6;  c = 5.678 },  @{ n = '夏至'; m = 6;  c = 21.37 },
    @{ n = '小暑'; m = 7;  c = 7.108 },  @{ n = '大暑'; m = 7;  c = 22.83 },
    @{ n = '立秋'; m = 8;  c = 7.5 },    @{ n = '处暑'; m = 8;  c = 23.13 },
    @{ n = '白露'; m = 9;  c = 7.646 },  @{ n = '秋分'; m = 9;  c = 23.042 },
    @{ n = '寒露'; m = 10; c = 8.318 },  @{ n = '霜降'; m = 10; c = 23.438 },
    @{ n = '立冬'; m = 11; c = 7.438 },  @{ n = '小雪'; m = 11; c = 22.36 },
    @{ n = '大雪'; m = 12; c = 7.18 },   @{ n = '冬至'; m = 12; c = 21.94 }
)

function Write-RemLog {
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

function Invoke-SleepRoute {
    param([string]$Action)
    $rt = Read-JsonFile 'E:\dsh-home\.dsh\profiles\web\node_modules\dsh-pet\data\standalone-runtime.json'
    if ($null -eq $rt -or -not $rt.token) {
        Write-RemLog 'WARN 读不到 token（鱼没跑？），sleep-control 本轮不记去重'
        return $false
    }
    $route = 'http://127.0.0.1:3080/dsh-pet-7340/' + $Action + '?pet=main'
    try {
        $resp = Invoke-RestMethod -Method Post -Uri $route -Headers @{ 'x-dsh-pet-token' = [string]$rt.token } -TimeoutSec 10
        if ($resp -and $resp.ok -eq $true) {
            Write-RemLog ('sleep-control ' + $Action + ' 成功：sleeping=' + $resp.sleeping + ' changed=' + $resp.changed)
            return $true
        }
        Write-RemLog ('WARN sleep-control ' + $Action + ' 应答非 ok：' + ($resp | ConvertTo-Json -Compress -Depth 3))
        return $false
    } catch {
        Write-RemLog ('WARN sleep-control ' + $Action + ' 失败：' + $_.Exception.Message)
        return $false
    }
}

function Get-TaskDigest {
    $sb = New-Object System.Text.StringBuilder
    try {
        $inbox = Read-JsonFile 'E:\dsh-home\.dsh\dsh-pet\bridge\task-inbox.json'
        $tasks = @()
        if ($inbox -and $inbox.tasks) { $tasks = @($inbox.tasks) }
        $done    = @($tasks | Where-Object { $_.status -eq 'done' }).Count
        $pending = @($tasks | Where-Object { $_.status -eq 'pending' })
        $other   = $tasks.Count - $done - $pending.Count
        [void]$sb.AppendLine('任务台账（截至 ' + (Get-Date -Format 'MM-dd HH:mm') + '）：共 ' + $tasks.Count + ' 条，完成 ' + $done + '，排队 ' + $pending.Count + '，其他 ' + $other + '。')
        if ($pending.Count -gt 0) {
            [void]$sb.AppendLine('排队中：')
            foreach ($t in $pending) {
                [void]$sb.AppendLine('- ' + $t.id + '：' + (([string]$t.description) -replace '\s+', ' '))
            }
        }
        $reported = @()
        $logPath = 'E:\dsh-home\.dsh\dsh-pet\bridge\task-log.jsonl'
        if (Test-Path -LiteralPath $logPath) {
            foreach ($l in @(Get-Content -LiteralPath $logPath -Encoding UTF8)) {
                if (-not $l.Trim()) { continue }
                try { $e = $l | ConvertFrom-Json; if ($e.type -eq 'result-reported') { $reported += $e } } catch {}
            }
        }
        $recent = @($reported | Select-Object -Last 5)
        if ($recent.Count -gt 0) {
            [void]$sb.AppendLine('最近完成回报：')
            foreach ($e in $recent) {
                $r = ([string]$e.result -replace '\s+', ' ')
                if ($r.Length -gt 60) { $r = $r.Substring(0, 60) + '…' }
                [void]$sb.AppendLine('- ' + $e.taskId + '：' + $r)
            }
        }
    } catch { [void]$sb.AppendLine('任务台账生成异常：' + $_.Exception.Message) }
    return $sb.ToString().Trim()
}

function Get-WmoDesc {
    param([int]$Code)
    switch ($Code) {
        0  { '晴' } 1 { '基本晴' } 2 { '局部多云' } 3 { '阴' }
        45 { '雾' } 48 { '雾凇' }
        51 { '毛毛雨(轻)' } 53 { '毛毛雨(中)' } 55 { '毛毛雨(浓)' }
        56 { '冻毛毛雨(轻)' } 57 { '冻毛毛雨(浓)' }
        61 { '小雨' } 63 { '中雨' } 65 { '大雨' }
        66 { '冻雨(轻)' } 67 { '冻雨(浓)' }
        71 { '小雪' } 73 { '中雪' } 75 { '大雪' } 77 { '雪粒' }
        80 { '阵雨(轻)' } 81 { '阵雨(中)' } 82 { '阵雨(强)' }
        85 { '阵雪(轻)' } 86 { '阵雪(强)' }
        95 { '雷阵雨' } 96 { '雷阵雨伴小冰雹' } 99 { '雷阵雨伴大冰雹' }
        default { '未知天气(code ' + $Code + ')' }
    }
}

function Get-WeatherReport {
    param([string]$Lat, [string]$Lon, [string]$Today)
    # 返回 @{weather;rainprob;advice} 或 $null（取数失败/节流，调用方不记去重下轮重试）。
    # 当日缓存 90 分钟内复用；取数尝试 15 分钟节流（state\weather-cache.json）。
    $cache = Read-JsonFile $WeatherCacheFile
    $cacheData = $null; $lastSuccess = [long]0; $lastAttempt = [long]0
    if ($cache) {
        if ($cache.data) { $cacheData = $cache.data }
        if ($cache.lastSuccessTs) { $lastSuccess = [long]$cache.lastSuccessTs }
        if ($cache.lastAttemptTs) { $lastAttempt = [long]$cache.lastAttemptTs }
    }
    $useCache = ($cacheData -and ([string]$cacheData.date -eq $Today) -and (($nowMs - $lastSuccess) -lt 5400000))
    if (-not $useCache) {
        if (($nowMs - $lastAttempt) -lt 900000) {
            Write-RemLog 'WARN weather 取数节流（15 分钟内已试过），本轮跳过不记去重'
            return $null
        }
        $url = 'https://api.open-meteo.com/v1/forecast?latitude=' + $Lat + '&longitude=' + $Lon + '&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max&timezone=Asia%2FShanghai&forecast_days=1'
        $resp = $null
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            $resp = Invoke-RestMethod -Uri $url -TimeoutSec 12 -UseBasicParsing
        } catch {
            Write-RemLog ('WARN weather 取数失败：' + $_.Exception.Message)
            try {
                [System.IO.File]::WriteAllText($WeatherCacheFile, (([PSCustomObject]@{ lastAttemptTs = $nowMs; lastSuccessTs = $lastSuccess; data = $cacheData } | ConvertTo-Json -Depth 5)), (New-Object System.Text.UTF8Encoding($false)))
            } catch {}
            return $null
        }
        try {
            $d = $resp.daily
            if (-not $d -or -not $d.time -or @($d.time).Count -lt 1) { throw '应答缺 daily 字段' }
            $wcode = [int]@($d.weather_code)[0]
            $tmax = [double]@($d.temperature_2m_max)[0]
            $tmin = [double]@($d.temperature_2m_min)[0]
            $rprobRaw = @($d.precipitation_probability_max)[0]
            if ($null -eq $rprobRaw) { $rprob = -1 } else { $rprob = [int]$rprobRaw }
            $wdate = [string]@($d.time)[0]
            $cacheData = [PSCustomObject]@{ date = $wdate; code = $wcode; tmax = $tmax; tmin = $tmin; rainprob = $rprob }
            [System.IO.File]::WriteAllText($WeatherCacheFile, (([PSCustomObject]@{ lastAttemptTs = $nowMs; lastSuccessTs = $nowMs; data = $cacheData } | ConvertTo-Json -Depth 5)), (New-Object System.Text.UTF8Encoding($false)))
            Write-RemLog ('weather 取数成功：' + $wdate + ' code=' + $wcode + ' ' + $tmin + '~' + $tmax + 'C rainprob=' + $rprob)
        } catch {
            Write-RemLog ('WARN weather 应答解析失败：' + $_.Exception.Message)
            try {
                [System.IO.File]::WriteAllText($WeatherCacheFile, (([PSCustomObject]@{ lastAttemptTs = $nowMs; lastSuccessTs = $lastSuccess; data = $cacheData } | ConvertTo-Json -Depth 5)), (New-Object System.Text.UTF8Encoding($false)))
            } catch {}
            return $null
        }
    }
    $desc = Get-WmoDesc ([int]$cacheData.code)
    $tminR = [math]::Round([double]$cacheData.tmin)
    $tmaxR = [math]::Round([double]$cacheData.tmax)
    $rprob = [int]$cacheData.rainprob
    $rainprobText = '未知'
    if ($rprob -ge 0) { $rainprobText = [string]$rprob + '%' }
    $advice = ''
    $c = [int]$cacheData.code
    $rainy = (($c -ge 51 -and $c -le 67) -or ($c -ge 80 -and $c -le 82) -or ($c -ge 95) -or ($rprob -ge 50))
    if ($rainy) { $advice += '，出门记得带伞~' }
    if ($tminR -le 10) { $advice += '，早晚凉注意保暖~' }
    if ($tmaxR -ge 33) { $advice += '，天热记得补水防暑~' }
    return @{
        weather  = ($desc + '，' + [string]$tminR + '~' + [string]$tmaxR + '°C')
        rainprob = $rainprobText
        advice   = $advice
    }
}

function Get-SolarTermForDate {
    param([datetime]$Date)
    # 寿星通式：day = int(Y*0.2422 + C) - L（Y=年后两位；m<=6 用 int(Y/4)，m>=7 用 int((Y-1)/4)）
    $y = $Date.Year % 100
    foreach ($t in $solarTerms) {
        if ([int]$t.m -ne $Date.Month) { continue }
        $L = 0
        if ($t.m -le 6) { $L = [math]::Floor($y / 4) } else { $L = [math]::Floor(($y - 1) / 4) }
        $day = [math]::Floor($y * 0.2422 + $t.c) - $L
        if ([int]$day -eq $Date.Day) { return [string]$t.n }
    }
    return $null
}

function Get-SolarTermTip {
    param([string]$Name)
    switch ($Name) {
        '冬至' { '冬至快乐~北方饺子南方汤圆，今晚过后昼渐长' }
        '夏至' { '夏至快乐~日头最长的时候，记得吃面' }
        '立春' { '立春啦~咬春吃萝卜，暖和日子快来了' }
        '立夏' { '立夏啦~称人吃蛋，夏天开始' }
        '立秋' { '立秋啦~咬秋，贴秋膘' }
        '立冬' { '立冬啦~北方饺子，天冷了注意保暖' }
        '清明' { '清明时节~踏青插柳，别忘了青团' }
        '春分' { '春分~昼夜平分，注意冷暖交替' }
        '秋分' { '秋分~昼夜平分，注意冷暖交替' }
        '小寒' { '小寒~天寒地冻，注意保暖，腊味正香' }
        '大寒' { '大寒~一年中最冷的时候，注意保暖' }
        '小暑' { '小暑~暑气渐浓，防暑降温补水' }
        '大暑' { '大暑~烈日炎炎，绿豆汤走起' }
        '惊蛰' { '惊蛰啦~春雷始鸣，万物复苏' }
        '雨水' { '雨水啦~春回大地，注意倒春寒' }
        default { '二十四节气之一~' }
    }
}

function Ensure-CalendarFresh {
    param([datetime]$Now)
    # 保证 calendar.json 覆盖当前年份且非陈旧（>45 天）；否则尝试刷新（6 小时节流）。
    # 返回日历对象（可能为 $null＝从无到有且拉取失败）。
    $cal = Read-JsonFile $CalendarFile
    $yearStr = [string]$Now.Year
    $coversYear = $false
    $stale = $true
    if ($cal -and $cal.days -and @($cal.days).Count -gt 0) {
        foreach ($d in @($cal.days)) {
            if ([string]$d.date -like ($yearStr + '-*')) { $coversYear = $true; break }
        }
        if ($coversYear -and $cal.updatedAt) {
            try {
                # 注意：PS 5.1 下 [datetime]-[DateTimeOffset] 无重载会抛错，须先 .LocalDateTime 转同型
                $upd = [DateTimeOffset]::Parse([string]$cal.updatedAt).LocalDateTime
                $stale = (($Now - $upd).TotalDays -gt 45)
            } catch { $stale = $true }
        }
    }
    if ($coversYear -and -not $stale) { return $cal }
    $rs = Read-JsonFile $CalRefreshFile
    $lastAttempt = [long]0
    if ($rs -and $rs.lastAttemptTs) { $lastAttempt = [long]$rs.lastAttemptTs }
    $nowMs2 = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if (($nowMs2 - $lastAttempt) -lt 21600000) { return $cal }
    Write-RemLog ('calendar 刷新尝试（缺 ' + $yearStr + ' 数据或超 45 天未更新）')
    $fresh = $null
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    foreach ($base in @('https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/', 'https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/')) {
        try {
            $j = Invoke-RestMethod -Uri ($base + $yearStr + '.json') -TimeoutSec 12 -UseBasicParsing
            if ($j -and $j.days -and @($j.days).Count -gt 0) { $fresh = $j; break }
        } catch { Write-RemLog ('WARN calendar 拉取失败（' + $base + '）：' + $_.Exception.Message) }
    }
    try {
        [System.IO.File]::WriteAllText($CalRefreshFile, (([PSCustomObject]@{ lastAttemptTs = $nowMs2 } | ConvertTo-Json)), (New-Object System.Text.UTF8Encoding($false)))
    } catch {}
    if (-not $fresh) {
        Write-RemLog 'WARN calendar 刷新失败，沿用现有数据'
        return $cal
    }
    $others = @()
    if ($cal -and $cal.days) { $others = @($cal.days | Where-Object { [string]$_.date -notlike ($yearStr + '-*') }) }
    $all = @($others)
    foreach ($d in @($fresh.days)) {
        $all += [PSCustomObject]@{ name = [string]$d.name; date = [string]$d.date; isOffDay = [bool]$d.isOffDay }
    }
    $all = @($all | Sort-Object { [string]$_.date })
    $newCal = [PSCustomObject]@{
        updatedAt = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        source    = 'NateScarlet/holiday-cn (github) 据国务院办公厅公告整理'
        note      = 'days: isOffDay=true 为法定节假日, false 为调休上班日。evaluate-reminders.ps1 的 holiday 类型在缺当前年份数据或超45天未更新时自动刷新本文件。'
        days      = $all
    }
    try {
        [System.IO.File]::WriteAllText($CalendarFile, ($newCal | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
        Write-RemLog ('calendar 刷新成功：' + $yearStr + ' 新 ' + @($fresh.days).Count + ' 条，合计 ' + $all.Count + ' 条')
    } catch {
        Write-RemLog ('ERROR calendar 写入失败：' + $_.Exception.Message)
    }
    return $newCal
}

function Get-WeeklyDigest {
    param([datetime]$Now)
    $sb = New-Object System.Text.StringBuilder
    try {
        $dow = [int]$Now.DayOfWeek    # 0=周日
        $weekStart = $Now.Date.AddDays(-((($dow + 6) % 7)))    # 本周一 00:00
        $weekStartMs = ([DateTimeOffset]$weekStart).ToUnixTimeMilliseconds()
        [void]$sb.AppendLine('每周周报（' + $weekStart.ToString('MM-dd') + ' ~ ' + $Now.ToString('MM-dd') + '）：')
        # 一、任务统计
        $inbox = Read-JsonFile $TaskInboxFile
        $tasks = @()
        if ($inbox -and $inbox.tasks) { $tasks = @($inbox.tasks) }
        $newThisWeek = @()
        foreach ($t in $tasks) {
            $tms = [long]0
            if ($t.ts) { $tms = [long]$t.ts } elseif ($t.submittedAt) { $tms = [long]$t.submittedAt } elseif ($t.createdAt) { $tms = [long]$t.createdAt }
            if ($tms -ge $weekStartMs) { $newThisWeek += $t }
        }
        $doneWeek = @($newThisWeek | Where-Object { $_.status -eq 'done' }).Count
        $pendingAll = @($tasks | Where-Object { $_.status -eq 'pending' })
        [void]$sb.AppendLine('一、任务：本周新接 ' + $newThisWeek.Count + ' 条，其中完成 ' + $doneWeek + ' 条；当前累计排队 ' + $pendingAll.Count + ' 条。')
        if ($pendingAll.Count -gt 0) {
            foreach ($t in @($pendingAll | Select-Object -First 3)) {
                [void]$sb.AppendLine('- 排队：' + $t.id + '：' + (([string]$t.description) -replace '\s+', ' '))
            }
        }
        $reportedWeek = 0
        if (Test-Path -LiteralPath $TaskLogFile) {
            foreach ($l in @(Get-Content -LiteralPath $TaskLogFile -Encoding UTF8)) {
                if (-not $l.Trim()) { continue }
                try {
                    $e = $l | ConvertFrom-Json
                    if ($e.type -eq 'result-reported' -and $e.ts -and ([long]$e.ts) -ge $weekStartMs) { $reportedWeek++ }
                } catch {}
            }
        }
        [void]$sb.AppendLine('    本周结果回报 ' + $reportedWeek + ' 条。')
        # 二、代理活动
        $disp = Read-JsonFile (Join-Path $StateDir 'dispatched.json')
        $dispWeek = 0
        $toCounts = @{}
        if ($disp -and $disp.ids) {
            foreach ($p in $disp.ids.PSObject.Properties) {
                $at = ''
                if ($p.Value -and $p.Value.at) { $at = [string]$p.Value.at }
                try {
                    $atDt = [datetime]::Parse($at)
                    if ($atDt -ge $weekStart) {
                        $dispWeek++
                        $to = 'unknown'
                        if ($p.Value.to) { $to = [string]$p.Value.to }
                        if ($toCounts.ContainsKey($to)) { $toCounts[$to] = $toCounts[$to] + 1 } else { $toCounts[$to] = 1 }
                    }
                } catch {}
            }
        }
        $toParts = @()
        foreach ($k in @($toCounts.Keys | Sort-Object)) { $toParts += ($k + ' ' + [string]$toCounts[$k] + ' 次') }
        $toText = ''
        if ($toParts.Count -gt 0) { $toText = '（' + ($toParts -join '，') + '）' }
        [void]$sb.AppendLine('二、代理活动：派发 ' + $dispWeek + ' 次' + $toText + '。')
        # 三、备份健康（日备按日目录存在为准；周备查 周备\ 下本周日期目录）
        $bkOk = 0; $bkMiss = @(); $wkOk = 0
        for ($d = $weekStart; $d -le $Now.Date; $d = $d.AddDays(1)) {
            $ds = $d.ToString('yyyy-MM-dd')
            if (Test-Path -LiteralPath (Join-Path $BackupRoot $ds)) { $bkOk++ } else { $bkMiss += $d.ToString('MM-dd') }
            if (Test-Path -LiteralPath (Join-Path (Join-Path $BackupRoot '周备') $ds)) { $wkOk++ }
        }
        $bkText = '三、备份：日备正常 ' + $bkOk + ' 天'
        if ($bkMiss.Count -gt 0) { $bkText += '，缺 ' + ($bkMiss -join '、') }
        $bkText += '；周备本周已跑 ' + $wkOk + ' 次。'
        [void]$sb.AppendLine($bkText)
        # 四、下周节假日预告（按名称聚合区间）
        $nextStart = $weekStart.AddDays(7)
        $nextEnd = $weekStart.AddDays(13)
        $cal = Read-JsonFile $CalendarFile
        $upFirst = @{}; $upLast = @{}; $upOrder = @()
        if ($cal -and $cal.days) {
            foreach ($d in @($cal.days)) {
                if (-not $d.isOffDay) { continue }
                $ds = [string]$d.date
                if ($ds -ge $nextStart.ToString('yyyy-MM-dd') -and $ds -le $nextEnd.ToString('yyyy-MM-dd')) {
                    $nm = [string]$d.name
                    if (-not $upFirst.ContainsKey($nm)) {
                        $upFirst[$nm] = $ds.Substring(5); $upLast[$nm] = $ds.Substring(5); $upOrder += $nm
                    } else {
                        $upLast[$nm] = $ds.Substring(5)
                    }
                }
            }
        }
        if ($upOrder.Count -gt 0) {
            $upParts = @()
            foreach ($nm in $upOrder) {
                $rg = $upFirst[$nm]
                if ($upLast[$nm] -ne $upFirst[$nm]) { $rg += '~' + $upLast[$nm] }
                $upParts += ($nm + '（' + $rg + '）')
            }
            [void]$sb.AppendLine('四、下周节假日：' + ($upParts -join '，') + '。')
        } else {
            [void]$sb.AppendLine('四、下周节假日：无。')
        }
    } catch {
        [void]$sb.AppendLine('每周周报生成异常：' + $_.Exception.Message)
    }
    return $sb.ToString().Trim()
}

# 1) 读规则
if (-not (Test-Path -LiteralPath $RulesFile)) {
    Write-RemLog 'WARN reminders.json 不存在，跳过本轮'
    exit 0
}
$rules = Read-JsonFile $RulesFile
if ($null -eq $rules) {
    Write-RemLog 'WARN reminders.json 解析失败，跳过本轮'
    exit 0
}
if ($rules -isnot [Array]) { $rules = @($rules) }

$last = Read-JsonFile $LastFile
if ($null -eq $last) { $last = [PSCustomObject]@{} }

$now   = Get-Date
$today = $now.ToString('yyyy-MM-dd')
$nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$fired = @()

# 2) 逐规则判到期
foreach ($rule in $rules) {
    if ($null -eq $rule) { continue }
    if ($rule.enabled -eq $false) { continue }
    if (-not $rule.id -or -not $rule.kind -or -not $rule.when) {
        Write-RemLog ('WARN 规则字段不全，跳过：' + ($rule | ConvertTo-Json -Compress -Depth 3))
        continue
    }
    if (-not $rule.template -and ([string]$rule.kind -ne 'sleep-control') -and ([string]$rule.kind -ne 'holiday')) {
        Write-RemLog ('WARN 规则缺 template，跳过：' + ($rule | ConvertTo-Json -Compress -Depth 3))
        continue
    }
    $id   = [string]$rule.id
    $kind = [string]$rule.kind
    $when = ([string]$rule.when).Trim()

    $recProp  = $last.PSObject.Properties[$id]
    $lastDate = ''
    $lastTs   = [long]0
    if ($recProp -and $recProp.Value) {
        if ($recProp.Value.lastDate) { $lastDate = [string]$recProp.Value.lastDate }
        if ($recProp.Value.lastTs)   { $lastTs   = [long]$recProp.Value.lastTs }
    }

    $due = $false
    switch ($kind) {
        'birthday' {
            if ($now.ToString('MM-dd') -eq $when -and $lastDate -ne $today) { $due = $true }
        }
        'time' {
            try {
                $target = $now.Date.Add([timespan]::Parse($when))
                if ($now -ge $target -and $lastDate -ne $today) { $due = $true }
            } catch { Write-RemLog ('WARN time 规则 ' + $id + ' when 非法：' + $when) }
        }
        'interval' {
            if ($when -match '^(\d{1,2}:\d{2})-(\d{1,2}:\d{2})/(\d+)$') {
                try {
                    $winStart = $now.Date.Add([timespan]::Parse($Matches[1]))
                    $winEnd   = $now.Date.Add([timespan]::Parse($Matches[2]))
                    $everyMs  = [long]$Matches[3] * 60000
                    if ($now -ge $winStart -and $now -le $winEnd) {
                        if ($lastTs -le 0) { $due = $true }
                        elseif (($nowMs - $lastTs) -ge $everyMs) { $due = $true }
                    }
                } catch { Write-RemLog ('WARN interval 规则 ' + $id + ' when 解析失败：' + $when) }
            } else {
                Write-RemLog ('WARN interval 规则 ' + $id + ' when 格式应为 HH:mm-HH:mm/N：' + $when)
            }
        }
        'guard' {
            try {
                $target = $now.Date.Add([timespan]::Parse($when))
                if ($now -ge $target -and $lastDate -ne $today) { $due = $true }
            } catch { Write-RemLog ('WARN guard 规则 ' + $id + ' when 非法：' + $when) }
        }
        'sleep-control' {
            try {
                $target = $now.Date.Add([timespan]::Parse($when))
                if ($now -ge $target -and $lastDate -ne $today) { $due = $true }
            } catch { Write-RemLog ('WARN sleep-control 规则 ' + $id + ' when 非法：' + $when) }
        }
        'task-digest' {
            try {
                $target = $now.Date.Add([timespan]::Parse($when))
                if ($now -ge $target -and $lastDate -ne $today) { $due = $true }
            } catch { Write-RemLog ('WARN task-digest 规则 ' + $id + ' when 非法：' + $when) }
        }
        'weather' {
            try {
                $target = $now.Date.Add([timespan]::Parse($when))
                if ($now -ge $target -and $lastDate -ne $today) { $due = $true }
            } catch { Write-RemLog ('WARN weather 规则 ' + $id + ' when 非法：' + $when) }
        }
        'weekly-digest' {
            $dayNum = 0
            if ($null -ne $rule.day -and ([string]$rule.day).Trim() -ne '') {
                $dn = 0
                if ([int]::TryParse(([string]$rule.day).Trim(), [ref]$dn) -and $dn -ge 0 -and $dn -le 6) { $dayNum = $dn }
                else { Write-RemLog ('WARN weekly-digest 规则 ' + $id + ' day 应为 0-6（0=周日），实际：' + $rule.day + '，按缺省周日处理') }
            }
            try {
                $target = $now.Date.Add([timespan]::Parse($when))
                if ([int]$now.DayOfWeek -eq $dayNum -and $now -ge $target -and $lastDate -ne $today) { $due = $true }
            } catch { Write-RemLog ('WARN weekly-digest 规则 ' + $id + ' when 非法：' + $when) }
        }
        'holiday' {
            try {
                $target = $now.Date.Add([timespan]::Parse($when))
                if ($now -ge $target -and $lastDate -ne $today) { $due = $true }
            } catch { Write-RemLog ('WARN holiday 规则 ' + $id + ' when 非法：' + $when) }
        }
        default {
            Write-RemLog ('WARN 未知 kind：' + $kind + '（规则 ' + $id + '）')
        }
    }

    if ($Force -and -not $due) { $due = $true }
    if (-not $due) { continue }

    $text = [string]$rule.template
    $inject = $true    # 每轮重置：PS 变量跨 foreach 迭代存活，sleep-control 置过 $false 会残留
    if ($kind -eq 'guard') {
        $summaryText = ''
        $guardCode = -1
        try {
            $out = @(& powershell -NoProfile -ExecutionPolicy Bypass -File $GuardPs1 -Check 2>&1)
            $guardCode = $LASTEXITCODE
            $sumLines = @($out | Where-Object { [string]$_ -match '汇总：' })
            if ($sumLines.Count -gt 0) { $summaryText = [string]$sumLines[-1] }
            else { $summaryText = '体检输出未找到汇总行' }
        } catch {
            $summaryText = '体检执行异常：' + $_.Exception.Message
        }
        $text = $text.Replace('{guard-summary}', ($summaryText + ' exit=' + $guardCode))
    }
    if ($kind -eq 'sleep-control') {
        $action = ''
        if ($rule.action) { $action = ([string]$rule.action).Trim().ToLower() }
        if ($action -ne 'sleep' -and $action -ne 'wake') {
            Write-RemLog ('WARN sleep-control 规则 ' + $id + ' action 应为 sleep|wake，实际：' + $action)
            continue
        }
        if (-not (Invoke-SleepRoute $action)) { continue }   # 路由失败不记去重，下轮重试
        $inject = $false                                       # 睡/醒路由自带气泡，不进记忆
        $text = 'sleep-control ' + $action + ' 已执行'
    }
    if ($kind -eq 'task-digest') {
        $text = $text.Replace('{digest}', (Get-TaskDigest))
    }
    if ($kind -eq 'weather') {
        $wlat = '23.1291'; $wlon = '113.2644'
        if ($rule.lat) { $wlat = ([string]$rule.lat).Trim() }
        if ($rule.lon) { $wlon = ([string]$rule.lon).Trim() }
        $wr = Get-WeatherReport $wlat $wlon $today
        if ($null -eq $wr) { continue }   # 取数失败/节流：不记去重，下轮重试
        $text = $text.Replace('{weather}', $wr.weather).Replace('{rain-prob}', $wr.rainprob).Replace('{advice}', $wr.advice)
    }
    if ($kind -eq 'weekly-digest') {
        $text = $text.Replace('{digest}', (Get-WeeklyDigest $now))
    }
    if ($kind -eq 'holiday') {
        $cal = Ensure-CalendarFresh $now
        $dateStr = $now.ToString('yyyy-MM-dd')
        $hasHol = $false; $holName = ''; $holOff = $false
        if ($cal -and $cal.days) {
            foreach ($d in @($cal.days)) {
                if ([string]$d.date -eq $dateStr) {
                    $hasHol = $true; $holName = [string]$d.name; $holOff = [bool]$d.isOffDay
                    break
                }
            }
        }
        $termName = Get-SolarTermForDate $now
        $parts = @()
        if ($hasHol) {
            if ($holOff) { $parts += ('节假日提醒：今天是' + $holName + '假期，好好放松~') }
            else { $parts += ('调休提醒：今天是调休上班日（补' + $holName + '），定好闹钟别迟到~') }
        }
        if ($termName) { $parts += ('节气提醒：今天是' + $termName + '，' + (Get-SolarTermTip $termName)) }
        $text = $parts -join '；'
        if (-not $text) { continue }   # 非假日非节气：静默，不记去重（下轮再查）
    }

    $fired += [PSCustomObject]@{ id = $id; text = $text; ts = $nowMs; date = $today; inject = $inject }
}

if ($fired.Count -eq 0) { exit 0 }

# 3) 逐条注入（bridge result 通道；sleep-control 已走路由，只记日志）
foreach ($f in $fired) {
    if ($f.inject -eq $false) {
        Write-RemLog ('已执行 ' + $f.id + ' | ' + $f.text)
        continue
    }
    $taskId = 'reminder-' + $f.id + '-' + $f.ts
    $out = @()
    $code = -1
    try {
        $out  = @(& $NodeExe $BridgeJs result $taskId $f.text 2>&1)
        $code = $LASTEXITCODE
    } catch {
        Write-RemLog ('ERROR bridge 调用异常（' + $f.id + '）：' + $_.Exception.Message)
        continue
    }
    if ($code -eq 0) {
        Write-RemLog ('已注入 ' + $taskId + ' | ' + $f.text)
    } else {
        Write-RemLog ('ERROR bridge 返回 ' + $code + '（' + $f.id + '）：' + ($out -join ' '))
    }
}

# 4) 回写 reminders-last（-Force 不回写）
if (-not $Force) {
    foreach ($f in $fired) {
        if (-not $last.PSObject.Properties[$f.id]) {
            $last | Add-Member -MemberType NoteProperty -Name $f.id -Value ([PSCustomObject]@{ lastTs = [long]0; lastDate = '' })
        }
        $r = $last.PSObject.Properties[$f.id].Value
        $r.lastTs   = $f.ts
        $r.lastDate = $f.date
    }
    try {
        if (-not (Test-Path -LiteralPath $StateDir)) { New-Item -ItemType Directory -Path $StateDir -Force | Out-Null }
        [System.IO.File]::WriteAllText($LastFile, ($last | ConvertTo-Json -Depth 5), (New-Object System.Text.UTF8Encoding($false)))
    } catch {
        Write-RemLog ('ERROR reminders-last 写入失败：' + $_.Exception.Message)
    }
}

exit 0