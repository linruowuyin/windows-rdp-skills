<#
.SYNOPSIS
    彻底卸载：把这台机器恢复成「没装过这个 skill」的状态，连提权通道一起清掉。
.DESCRIPTION
    与 restore.ps1 的区别是「还原到哪个时点」和「清到多干净」：
      restore   -> 回到最近一次部署前（LATEST），保留通道，方便下次继续用；
      uninstall -> 回到最早一次部署前（真正的原始状态），最后注销提权通道，
                   并清掉 ProgramData 下的运行时产物。
    为什么用最早快照而不是 LATEST：中间若发生过「部署 -> 半还原 -> 再部署」，
    LATEST 记录的已经是前几轮残留，拿它还原只会把残留当原状保留。
.EXAMPLE
    prepare_run.ps1 -Action uninstall      # 通道在就零点击跑完
    uninstall.ps1 -Force                   # 已是管理员时直接跑
#>
[CmdletBinding()]
param([string]$BackupPath, [switch]$Force)

$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_snapshot.ps1')
$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir "uninstall_$(Get-Date -Format yyyyMMdd_HHmmss).log"
function Log($m) { Write-SkillLog -Message $m -LogFile $log }

# ---------- 1. 选快照：最早的那份才是真正的原始状态 ----------
# 两个位置一起看：ProgramData\RdpMulti\backups 与 skill\logs（旧版）。
if (-not $BackupPath) {
    $cands = @(Get-SnapshotList -SkillRoot $skillRoot |
        Where-Object { Test-Path (Join-Path $_ 'manifest.json') } |
        Sort-Object)
    if ($cands.Count -eq 0) {
        Log 'RESULT: NO_SNAPSHOT —— 找不到任何可用快照，无法判断原始状态，已中止（未改动系统）。'
        Log '若确定要清，可加 -BackupPath 指定一份快照目录。'
        exit 8
    }
    # 目录名带 yyyyMMdd_HHmmss，按名字排序即时间顺序
    $BackupPath = $cands[0]
    $others = @($cands | Select-Object -Skip 1)
    Log ("选中最早快照: {0}" -f (Split-Path $BackupPath -Leaf))
    if ($others.Count -gt 0) {
        Log ("  其余 {0} 份是后续部署拍的（可能已含前轮残留），不作为原始状态依据：{1}" -f $others.Count, (($others | ForEach-Object { Split-Path $_ -Leaf }) -join ', '))
    }
}
if (-not (Test-Path (Join-Path $BackupPath 'manifest.json'))) {
    Log "RESULT: NO_SNAPSHOT —— $BackupPath 缺 manifest.json"
    exit 8
}

# ---------- 2. 管理员权限 ----------
if (-not (Ensure-Admin -ScriptPath $PSCommandPath -BoundParams $PSBoundParameters -ChannelAction 'uninstall')) { exit }
Log "管理员权限 OK（$([Security.Principal.WindowsIdentity]::GetCurrent().Name)）"

if (-not $Force) {
    $c = Read-Host "将按 $BackupPath 把系统还原到最早一次部署前的状态，并注销提权通道 RdpMulti-Elevated、清空运行时产物。输入 YES 继续"
    if ($c -ne 'YES') { Log '用户取消，未做改动'; exit 0 }
}

Log '===== 阶段 1：还原系统（复用 restore.ps1） ====='
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$restoreArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + (Join-Path $PSScriptRoot 'restore.ps1') + '"'),
                 '-BackupPath', ('"' + $BackupPath + '"'), '-Force')
$r = & $psExe @restoreArgs 2>&1
$r | ForEach-Object { Log "  $_" }
Log ("restore.ps1 退出码 = {0}" -f $LASTEXITCODE)
if ($LASTEXITCODE -ne 0) {
    Log "RESULT: FAILED —— 系统还原未成功（exit=$LASTEXITCODE），已停止，未继续清理通道（否则会失去排查手段）。"
    exit $LASTEXITCODE
}

Log '===== 阶段 2：清掉快照还原覆盖不到的残留 ====='

# 2a. Restore-RegSnapshot 只写回快照里有的值，不会删「快照没有、现在有」的值。
#     上一轮部署留下的 MaxInstanceCount 就属于这类，不显式删就一直留在系统里。
$mi = (Get-ItemProperty $script:RdpPolicyKey -Name MaxInstanceCount -ErrorAction SilentlyContinue).MaxInstanceCount
if ($null -ne $mi) {
    try {
        Remove-ItemProperty -Path $script:RdpPolicyKey -Name MaxInstanceCount -ErrorAction Stop
        Log ("  已删除残留策略 RDPPolicy\MaxInstanceCount（原值 {0}）" -f $mi)
    } catch {
        Log ("  WARN: 删除 MaxInstanceCount 失败: {0}" -f $_.Exception.Message)
    }
} else {
    Log '  RDPPolicy\MaxInstanceCount 已不存在，跳过'
}

# 2b. 运行时产物。last_run.json 留给上层读本次结果，最后一步再删。
$prodDir = $script:RdpMultiPlanDir
foreach ($f in @('plan.json', 'last_deploy.log', 'run.json')) {
    $p = Join-Path $prodDir $f
    if (Test-Path $p) {
        Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue
        Log ("  已删除 {0}" -f $p)
    }
}

# ---------- 3. 收尾核对 ----------
Log '===== 清理后核对 ====='
$deny = (Get-ItemProperty $script:TsKey -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections
$sspu = (Get-ItemProperty $script:TsKey -Name fSingleSessionPerUser -ErrorAction SilentlyContinue).fSingleSessionPerUser
$miLeft = (Get-ItemProperty $script:RdpPolicyKey -Name MaxInstanceCount -ErrorAction SilentlyContinue).MaxInstanceCount
Log ("  远程桌面开关 fDenyTSConnections = {0}（1=关闭，即部署前的原始状态）" -f $deny)
Log ("  单会话限制 fSingleSessionPerUser = {0}" -f $sspu)
Log ("  MaxInstanceCount = {0}" -f $(if ($null -eq $miLeft) { '<不存在>' } else { $miLeft }))
Log ("  RdpMultiEnable 开机任务 = {0}" -f [bool](Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue))
$rdpUser = [bool](Get-LocalUser -Name 'rdp' -ErrorAction SilentlyContinue)
Log ("  rdp 账号 = {0}" -f $(if ($rdpUser) { '仍存在' } else { '已不存在' }))
$fwExists = [bool](Get-NetFirewallRule -DisplayName 'RDP-3389-TCP' -ErrorAction SilentlyContinue)
Log ("  防火墙规则 RDP-3389-TCP = {0}" -f $(if ($fwExists) { '仍存在' } else { '已删除' }))

# ---------- 4. 注销提权通道（最后一步：删掉之后就没人能再自动提权了） ----------
Log '===== 阶段 3：注销提权通道 ====='
$chan = Get-ScheduledTask -TaskName $script:RdpElevatedTaskName -ErrorAction SilentlyContinue
if ($chan) {
    try {
        Unregister-ScheduledTask -TaskName $script:RdpElevatedTaskName -Confirm:$false -ErrorAction Stop
        Log '  已注销 RdpMulti-Elevated（之后任何动作都需要人工提权）'
    } catch {
        Log ("  WARN: 注销通道失败: {0}" -f $_.Exception.Message)
    }
} else {
    Log '  RdpMulti-Elevated 不存在，跳过'
}

$chanLeft = [bool](Get-ScheduledTask -TaskName $script:RdpElevatedTaskName -ErrorAction SilentlyContinue)
$clean = (-not $chanLeft) -and (-not $rdpUser) -and ($null -eq $miLeft) -and (-not $fwExists)
if ($clean) {
    Log 'RESULT: UNINSTALLED —— 系统已回到部署前状态，提权通道已注销。'
} else {
    Log 'RESULT: UNINSTALLED_PARTIAL —— 主体已清理，但仍有残留项（见上方核对），需人工处理。'
}
Log "日志: $log"
