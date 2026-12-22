<#
.SYNOPSIS
    周备脚本（T-B，作者 Claude）

.DESCRIPTION
    由计划任务「大肥鱼周备」每周日 04:30 调用（在日备 04:00 之后）。
    把日备没覆盖的三组文件拷到双根 周备\<yyyy-MM-dd>\（镜像日备口径，Codex 裁決 f664f81）：
      E:\dsh-home\桌宠记忆备份\周备 与 C:\Users\Administrator\Documents\桌宠记忆备份\周备 双侧同写——
      E/D 同物理盘（Disk#0 希捷机械），C 在独立 NVMe（Disk#2），双根才是真跨盘：
      凭证\    .dsh\.credentials.yaml、.dsh\.anonymous-user-id
      bridge\  数据四件（task-inbox.json、task-outbox.json、task-log.jsonl、processed-tasks.json）
               加桥接代码两件（monitor.js、bridge-server.js；Codex 裁決 e0236b8 配套，
               git 与周备双覆盖桥接代码）
      鱼体扩展\ 根目录 *.ps1、rules\*、state\*（state 一并备以保证恢复后幂等；logs 不备）
    30 天保留：双根各自清理 周备\ 下超过 30 天的日期目录（与日备同口径；
    「周备」目录名非日期格式，日备脚本的清理循环天然跳过它，无冲突）。
    既有 backup-pet-memory.ps1 不动；所有源文件只读。

.NOTES
    PowerShell 5.1 兼容；UTF-8 with BOM。退出码：0=成功，1=有源缺失。
    结束时打印产物清单（相对路径＋字节数）。
#>
$ErrorActionPreference = 'Continue'
$DshHome   = 'E:\dsh-home'
$WeekRoots = @('E:\dsh-home\桌宠记忆备份\周备', 'C:\Users\Administrator\Documents\桌宠记忆备份\周备')
$DateStr   = Get-Date -Format 'yyyy-MM-dd'
$fail      = 0

function Ensure-Dir {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { New-Item -ItemType Directory -Path $Path -Force | Out-Null }
}

function Copy-If {
    param([string]$Src, [string]$DstDir)
    if (-not (Test-Path -LiteralPath $Src)) { return $false }
    Ensure-Dir $DstDir
    Copy-Item -LiteralPath $Src -Destination $DstDir -Force
    return $true
}

foreach ($WeekRoot in $WeekRoots) {
    $Dst = Join-Path $WeekRoot $DateStr

    # ---- 组1：凭证 ----
    $credDst = Join-Path $Dst '凭证'
    if (-not (Copy-If (Join-Path $DshHome '.dsh\.credentials.yaml') $credDst)) { Write-Output ('WARN 缺 .credentials.yaml（' + $WeekRoot + '）'); $fail = 1 }
    if (-not (Copy-If (Join-Path $DshHome '.dsh\.anonymous-user-id') $credDst)) { Write-Output ('WARN 缺 .anonymous-user-id（' + $WeekRoot + '）'); $fail = 1 }

    # ---- 组2：bridge 数据四件＋代码两件 ----
    $bridgeDst = Join-Path $Dst 'bridge'
    $bridgeSrc = Join-Path $DshHome '.dsh\dsh-pet\bridge'
    foreach ($f in @('task-inbox.json', 'task-outbox.json', 'task-log.jsonl', 'processed-tasks.json', 'monitor.js', 'bridge-server.js')) {
        if (-not (Copy-If (Join-Path $bridgeSrc $f) $bridgeDst)) { Write-Output ('WARN 缺 bridge\' + $f + '（' + $WeekRoot + '）'); $fail = 1 }
    }

    # ---- 组3：鱼体扩展（脚本＋rules＋state）----
    $extSrc = Join-Path $DshHome '鱼体扩展'
    $extDst = Join-Path $Dst '鱼体扩展'
    if (-not (Test-Path -LiteralPath $extSrc)) {
        Write-Output ('WARN 缺 鱼体扩展 目录（' + $WeekRoot + '）'); $fail = 1
    } else {
        Ensure-Dir $extDst
        Get-ChildItem -LiteralPath $extSrc -File -Filter *.ps1 -Force -ErrorAction SilentlyContinue |
            ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $extDst -Force }
        foreach ($sub in @('rules', 'state')) {
            $s = Join-Path $extSrc $sub
            if (Test-Path -LiteralPath $s) {
                $d = Join-Path $extDst $sub
                if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force }
                Copy-Item -LiteralPath $s -Destination $d -Recurse -Force
            }
        }
    }
}

# ---- 30 天保留（双根各自扫，仿日备口径）----
$cutoff = (Get-Date).AddDays(-30)
foreach ($root in $WeekRoots) {
    Get-ChildItem -LiteralPath $root -Directory -ErrorAction SilentlyContinue | Where-Object {
        $parsed = [datetime]::MinValue
        $ok = [datetime]::TryParseExact($_.Name, 'yyyy-MM-dd', [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$parsed)
        $ok -and $parsed -lt $cutoff
    } | Remove-Item -Recurse -Force
}

# ---- 产物清单（双根分别打印，供两侧核对一致）----
Write-Output ('weekly backup done ' + $DateStr + ' -> ' + ($WeekRoots -join ' ; '))
foreach ($WeekRoot in $WeekRoots) {
    $Dst2 = Join-Path $WeekRoot $DateStr
    Write-Output ('== root ' + $WeekRoot)
    if (Test-Path -LiteralPath $Dst2) {
        Get-ChildItem -LiteralPath $Dst2 -Recurse -File -ErrorAction SilentlyContinue |
            ForEach-Object { Write-Output ('  ' + $_.FullName.Substring($Dst2.Length + 1) + ' (' + $_.Length + 'B)') }
    }
}
if ($fail -eq 0) { exit 0 } else { exit 1 }