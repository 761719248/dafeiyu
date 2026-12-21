# 给 Coodesker 追加自定义分类（task-092493，作者 Claude）
# 照抄既有"Blend文件"类别（category\00000002, id=1100, tag=__catg_1100_）的注册表格式。
# 幂等：已存在同名分类键则覆盖其值。回退：删掉 00000007..00000009 三个键并重启 Coodesker。
$ErrorActionPreference = 'Stop'
$base = 'HKCU:\Software\Coodesker\setting\category'

function Set-Category {
    param([string]$Key, [int]$Id, [string]$Exts, [string]$Keywords, [string]$Title, [int]$ArrangeId)
    $path = Join-Path $base $Key
    if (-not (Test-Path $path)) { New-Item -Path $path -Force | Out-Null }
    Set-ItemProperty -Path $path -Name id        -Value $Id
    Set-ItemProperty -Path $path -Name exts      -Value $Exts
    Set-ItemProperty -Path $path -Name keywords  -Value $Keywords
    Set-ItemProperty -Path $path -Name title     -Value $Title
    Set-ItemProperty -Path $path -Name tag       -Value ('__catg_' + $Id + '_')
    Set-ItemProperty -Path $path -Name arrangeid -Value $ArrangeId
    Set-ItemProperty -Path $path -Name open      -Value 1
    Write-Output ('written: ' + $Key + ' title=' + $Title + ' id=' + $Id)
}

# 游戏：按名称通配匹配（lnk/url）
$gameKeywords = 'Anno*;117*;地平线*;Forza*;forza*;REDpre*;Terraria*;GTA*;gta*;vodka*;守望*;Overwatch*;植物大战*;吸血鬼*;VampireSurvivors*;奥日*;oriwotw*;麻将*;Demonic*;嗜血印*;赛博朋克*;2077*'
Set-Category -Key '00000007' -Id 1101 -Exts '.lnk;.url' -Keywords $gameKeywords -Title '游戏' -ArrangeId 60000042

# 3D资产：扩展名匹配（blend 系已被既有"Blend文件"类覆盖）
Set-Category -Key '00000008' -Id 1102 -Exts '.fbx;.c4d;.bmap;.obj;.abc;.usd;.ma;.mb' -Keywords '*' -Title '3D资产' -ArrangeId 60000043

# 脚本与程序：扩展名匹配
Set-Category -Key '00000009' -Id 1103 -Exts '.bat;.cmd;.py;.ahk;.ps1;.exe' -Keywords '*' -Title '脚本与程序' -ArrangeId 60000044

Write-Output '=== 当前全部分类 ==='
Get-ChildItem $base | ForEach-Object {
    $t = (Get-ItemProperty -Path $_.PSPath -Name title -ErrorAction SilentlyContinue).title
    Write-Output ($_.PSChildName + ' | ' + $t)
}