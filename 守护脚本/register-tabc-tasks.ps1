<#
.SYNOPSIS
    注册 §6 收尾三项计划任务（T-A/T-B/T-C，作者 Claude）

.DESCRIPTION
    大肥鱼桌宠自启   登录触发＋延迟60秒 → start-pet-if-absent.ps1
    大肥鱼周备       每周日 04:30      → backup-weekly.ps1
    大肥鱼tmp周清理  每周日 05:00      → dsh-pet-guard.ps1 -CleanupTmp -KeepDays 7
    幂等：同名任务先注销再注册。注册口径对齐「大肥鱼桥接保活」
    （Administrator/Interactive、MultipleInstances IgnoreNew、电池不停、可用时补跑）。
    guard 脚本本体不改（T-C 只引用）。

.NOTES
    PowerShell 5.1 兼容；UTF-8 with BOM。
#>
$ErrorActionPreference = 'Stop'
$Guard   = 'E:\dsh-home\守护脚本\dsh-pet-guard.ps1'
$Wrapper = 'E:\dsh-home\守护脚本\start-pet-if-absent.ps1'
$Weekly  = 'E:\dsh-home\守护脚本\backup-weekly.ps1'

function Register-TabcTask {
    param([string]$Name, [string]$Script, [string]$ExtraArgs, $Trigger, [string]$Description)
    $existing = Get-ScheduledTask -TaskName $Name -ErrorAction SilentlyContinue
    if ($existing) {
        Unregister-ScheduledTask -TaskName $Name -Confirm:$false
        Write-Output ($Name + '：旧任务已注销')
    }
    $arg = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $Script + '"'
    if ($ExtraArgs) { $arg = $arg + ' ' + $ExtraArgs }
    $act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument $arg
    $set = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    Register-ScheduledTask -TaskName $Name -Action $act -Trigger $Trigger -Settings $set -Description $Description | Out-Null
    $t = Get-ScheduledTask -TaskName $Name
    Write-Output ($Name + '：registered state=' + $t.State)
    foreach ($trg in $t.Triggers) {
        $extra = ''
        if ($trg.CimClass.CimClassName -eq 'MSFT_TaskLogonTrigger') { $extra = ' delay=' + $trg.Delay }
        Write-Output ('  trigger: ' + $trg.CimClass.CimClassName + ' enabled=' + $trg.Enabled + $extra)
    }
    $t.Principal | ForEach-Object { Write-Output ('  principal: ' + $_.UserId + ' / ' + $_.LogonType) }
    $info = Get-ScheduledTaskInfo -TaskName $Name
    Write-Output ('  next run: ' + $info.NextRunTime)
}

# T-A：登录＋60秒延迟
$tA = New-ScheduledTaskTrigger -AtLogOn
$tA.Delay = 'PT60S'
Register-TabcTask -Name '大肥鱼桌宠自启' -Script $Wrapper -ExtraArgs '' -Trigger $tA -Description '开机自启：standalone 未在跑时经 启动大肥鱼桌宠.cmd 拉起（T-A，作者 Claude）'

# T-B：每周日 04:30（timespan 构造，秒位确定归零）
$tB = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At (Get-Date).Date.Add([timespan]::Parse('04:30'))
Register-TabcTask -Name '大肥鱼周备' -Script $Weekly -ExtraArgs '' -Trigger $tB -Description '周备：凭证/bridge/鱼体扩展 拷至 桌宠记忆备份\周备\<日期>\，30天保留（T-B，作者 Claude）'

# T-C：每周日 05:00
$tC = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Sunday -At (Get-Date).Date.Add([timespan]::Parse('05:00'))
Register-TabcTask -Name '大肥鱼tmp周清理' -Script $Guard -ExtraArgs '-CleanupTmp -KeepDays 7' -Trigger $tC -Description '周清理：guard -CleanupTmp -KeepDays 7（T-C，作者 Claude）'