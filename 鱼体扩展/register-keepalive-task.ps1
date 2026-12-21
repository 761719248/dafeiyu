# 注册「大肥鱼桥接保活」计划任务（P0，作者 Claude）
# 幂等：已存在同名任务则先注销再注册。
# 触发：登录时 + 每 5 分钟重复（3650 天时长）；身份对齐既有任务（Administrator/Interactive）。
$ErrorActionPreference = 'Stop'

$TaskName = '大肥鱼桥接保活'
$existing = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if ($existing) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Output '旧任务已注销，重新注册'
}

$act = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "E:\dsh-home\鱼体扩展\ensure-bridge.ps1"'
$tLogon = New-ScheduledTaskTrigger -AtLogOn
$tRep = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 5) -RepetitionDuration (New-TimeSpan -Days 3650)
$set = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable

Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger @($tLogon, $tRep) -Settings $set -Description '大肥鱼桥接 monitor 保活＋看门狗单入口（P0，Claude）；日志 鱼体扩展\logs\ensure-bridge.log' | Out-Null

$t = Get-ScheduledTask -TaskName $TaskName
Write-Output ('registered: {0}  state={1}' -f $t.TaskName, $t.State)
foreach ($trg in $t.Triggers) {
    Write-Output ('trigger: {0}  enabled={1}' -f $trg.CimClass.CimClassName, $trg.Enabled)
}
$t.Principal | Format-List UserId, LogonType, RunLevel | Out-String | Write-Output
$info = Get-ScheduledTaskInfo -TaskName $TaskName
Write-Output ('next run: {0}' -f $info.NextRunTime)