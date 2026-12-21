<#
.SYNOPSIS
    代理状态行写入助手（P2 共用工具，作者 Claude）

.DESCRIPTION
    更新 agents-status.json 中自己那行：{agents:{<name>:{state,detail,ts}}}。
    读-改-写，写前即时重读以压缩并发竞争窗口；输出无 BOM UTF8（monitor.js 的
    JSON.parse 怕 BOM，Codex 侧脚本同理）。每个代理只覆盖自己的键。
    用法：
      .\update-agent-status.ps1 -Agent codex -State idle -Detail '等待 review'
      .\update-agent-status.ps1 -Agent claude -State working -Detail '搭建注入器' -Remove 移除该行

.NOTES
    PowerShell 5.1 兼容；本文件须保持 UTF-8 with BOM。
#>
param(
    [Parameter(Mandatory = $true)][string]$Agent,
    [string]$State = 'idle',
    [string]$Detail = '',
    [switch]$Remove
)
$ErrorActionPreference = 'Stop'

$StateDir   = 'E:\dsh-home\鱼体扩展\state'
$StatusFile = Join-Path $StateDir 'agents-status.json'

if (-not (Test-Path -LiteralPath $StateDir)) {
    New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
}

$data = $null
if (Test-Path -LiteralPath $StatusFile) {
    try { $data = Get-Content -LiteralPath $StatusFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $data = $null }
}
if ($null -eq $data) { $data = [PSCustomObject]@{ agents = [PSCustomObject]@{} } }
if ($null -eq $data.agents) { $data.agents = [PSCustomObject]@{} }

if ($Remove) {
    if ($data.agents.PSObject.Properties[$Agent]) {
        $data.agents.PSObject.Properties.Remove($Agent)
        Write-Output ('status removed: ' + $Agent)
    } else {
        Write-Output ('no such agent: ' + $Agent)
    }
} else {
    $line = [PSCustomObject]@{
        state  = $State
        detail = $Detail
        ts     = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }
    if ($data.agents.PSObject.Properties[$Agent]) {
        $data.agents.PSObject.Properties.Remove($Agent)
    }
    $data.agents | Add-Member -MemberType NoteProperty -Name $Agent -Value $line
    Write-Output ('status updated: ' + $Agent + ' | ' + $State + ' | ' + $Detail)
}

$json = $data | ConvertTo-Json -Depth 6
[System.IO.File]::WriteAllText($StatusFile, $json, (New-Object System.Text.UTF8Encoding($false)))