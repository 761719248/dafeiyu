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
    -Force：忽略到期判定注入全部 enabled 规则，但不回写 last（测试不占名额）。
    由 ensure-bridge.ps1 步4挂点每 5 分钟调用；写盘仅限 鱼体扩展\state\ 与 logs\。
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
    if (-not $rule.id -or -not $rule.kind -or -not $rule.when -or -not $rule.template) {
        Write-RemLog ('WARN 规则字段不全，跳过：' + ($rule | ConvertTo-Json -Compress -Depth 3))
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
        default {
            Write-RemLog ('WARN 未知 kind：' + $kind + '（规则 ' + $id + '）')
        }
    }

    if ($Force -and -not $due) { $due = $true }
    if (-not $due) { continue }

    $text = [string]$rule.template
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

    $fired += [PSCustomObject]@{ id = $id; text = $text; ts = $nowMs; date = $today }
}

if ($fired.Count -eq 0) { exit 0 }

# 3) 逐条注入（bridge result 通道）
foreach ($f in $fired) {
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