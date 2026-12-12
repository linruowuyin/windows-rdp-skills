<#
.SYNOPSIS
    一键回滚到部署前状态，主路径（rdpmulti）与兜底路径（rdpwrap）都覆盖。
.DESCRIPTION
    读取最近快照（或 -BackupPath 指定），纯 cmdlet 回滚：
    rdpmulti -> 注销开机任务 + 重启 TermService 清内存补丁；
    rdpwrap  -> 卸载 RDP Wrapper + 还原 ini；
    公共     -> 删本次新建用户、还原注册表、恢复服务启动类型、删防火墙规则。
    默认直接执行；-Force 跳过确认。
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File restore.ps1 -Force
#>
[CmdletBinding()]
param([string]$BackupPath, [switch]$Force)

$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_snapshot.ps1')
$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir "restore_$(Get-Date -Format yyyyMMdd_HHmmss).log"
function Log($m) { Write-SkillLog -Message $m -LogFile $log }
function Fail($m) { Log "ERROR: $m"; throw $m }

# ---------- 0. 自提权 ----------
if (-not (Ensure-Admin -ScriptPath $PSCommandPath -BoundParams $PSBoundParameters -ChannelAction 'restore')) { exit }

# ---------- 1. 定位快照 ----------
# 新位置（ProgramData\RdpMulti\backups）优先，旧位置（skill\logs）兼容早期部署。
if (-not $BackupPath) {
    $BackupPath = Get-LatestSnapshot -SkillRoot $skillRoot
    if (-not $BackupPath) { Fail '找不到快照，请用 -BackupPath 指定' }
}
if (-not (Test-Path $BackupPath)) { Fail "快照目录不存在: $BackupPath" }
$mp = Join-Path $BackupPath 'manifest.json'
if (-not (Test-Path $mp)) { Fail "快照缺少 manifest.json" }
$m = Get-Content $mp -Raw -Encoding UTF8 | ConvertFrom-Json
$mode = 'rdpwrap'
if (($m.PSObject.Properties.Name -contains 'Mode') -and $m.Mode) { $mode = [string]$m.Mode }
Log "快照: $BackupPath  部署时间: $($m.TimestampFull)  部署模式: $mode"

# 回滚的语义是「回到这个快照那个时点」，不是「关掉远程桌面」。
# 若部署前 RDP 本来就开着，还原后 3389 仍在监听是正确结果；不点明这一点，
# 报告里的 fDenyTSConnections=0 就会被读成回滚失败。
function Get-SnapshotValue {
    param([string]$File, [string]$Name)
    if (-not (Test-Path $File)) { return $null }
    try { $tree = Get-Content $File -Raw -Encoding UTF8 | ConvertFrom-Json } catch { return $null }
    $stack = New-Object System.Collections.Stack
    $stack.Push($tree)
    while ($stack.Count -gt 0) {
        $n = $stack.Pop()
        if ($n.AccessDenied) { continue }
        foreach ($v in @($n.Values)) {
            if ($v -and [string]$v.Name -eq $Name) { return $v.Value }
        }
        foreach ($c in @($n.SubKeys)) { if ($c) { $stack.Push($c) } }
    }
    return $null
}
$snapDeny = Get-SnapshotValue -File (Join-Path $BackupPath 'TerminalServer.json') -Name 'fDenyTSConnections'
$snapRdp = if ($null -eq $snapDeny) { '未知（快照未记录该值）' }
           elseif ([int]$snapDeny -eq 1) { '已关闭（回滚后 3389 不应监听）' }
           else { '已开启（回滚后 3389 仍监听属正常）' }
Log "回滚目标: 快照 $(Split-Path $BackupPath -Leaf) 所记录的部署前状态 —— 该时点远程桌面 $snapRdp"

if (($m.PSObject.Properties.Name -contains 'SnapshotEngine') -and $m.SnapshotEngine -ne 'cmdlet') {
    Log 'WARN: 旧版快照（reg.exe 导出），当前环境禁用 reg.exe，注册表部分需手动导入 .reg。'
}

# ---------- 1.5 算出要删哪些账号（确认前就要知道） ----------
# 账号未必是 deploy 那一趟建的：先打补丁、回 NEED_ACCOUNT、随后 add-user 补建时，
# manifest 的 Username / UserCreatedByDeploy 会是空的。只信 manifest 就会漏删，
# 系统看着还原了其实还留着一个能远程登录的账号。
# 以部署前名单 users_before.csv 为基准做差集，只删「之前没有、现在有」的账号。
$csvBefore = Join-Path $BackupPath 'users_before.csv'
$beforeNames = @{}
if (Test-Path $csvBefore) {
    try { Import-Csv -LiteralPath $csvBefore | ForEach-Object { $beforeNames[[string]$_.Name] = $true } } catch { }
}
$toDelete = New-Object System.Collections.Generic.List[string]
if ($m.Username -and $m.UserCreatedByDeploy) { $toDelete.Add([string]$m.Username) }
if ($beforeNames.Count -gt 0) {
    foreach ($u in (Get-LocalUser -ErrorAction SilentlyContinue)) {
        if (-not $beforeNames.ContainsKey($u.Name) -and -not $toDelete.Contains($u.Name)) { $toDelete.Add($u.Name) }
    }
} elseif (-not $m.UserCreatedByDeploy) {
    Log 'WARN: 快照缺 users_before.csv 且 manifest 未记录新建账号，无法判断该删谁，将跳过删号'
}

# ---------- 2. 确认 ----------
Log '===== 将回滚 ====='
if ($mode -eq 'rdpmulti') {
    Log "  rdpmulti 开机任务      : 注销 $($script:RdpMultiTaskName)，并重启 TermService 清除内存补丁"
} else {
    if ($m.RdpWrapperInstalledBefore) { Log '  RDP Wrapper           : 原本已装，不动' }
    else { Log '  RDP Wrapper           : 卸载' }
    if ($m.RdpWrapIniExisted) { Log '  rdpwrap.ini           : 还原副本' }
    else { Log '  rdpwrap.ini           : 原本无，随卸载移除' }
}
if ($toDelete.Count -gt 0) { Log "  本次新增账号          : 删除 $($toDelete -join ', ')" }
else { Log '  本次新增账号          : 无' }
Log '  远程桌面/多会话/防火墙 : 还原'
if (-not $Force) {
    $c = Read-Host '确认回滚？输入 YES（会中断当前远程会话）'
    if ($c -ne 'YES') { Log '用户取消，未做改动'; exit 0 }
}

# ---------- 3. 方案侧回滚 ----------
if ($mode -eq 'rdpmulti') {
    Log "注销开机任务 $($script:RdpMultiTaskName)..."
    $t = Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue
    if ($t) {
        Unregister-ScheduledTask -TaskName $script:RdpMultiTaskName -Confirm:$false
        Log '任务已注销（否则下次开机会把补丁重新打回去）'
    } else { Log '任务不存在，跳过' }
} else {
    if (-not $m.RdpWrapperInstalledBefore) {
        Log '卸载 RDP Wrapper...'
        $inst = 'C:\Program Files\RDP Wrapper\RDPWInst.exe'
        if (Test-Path $inst) { & $inst -u 2>&1 | ForEach-Object { Log $_ } }
        else { Log '未找到 RDPWInst.exe（可能已卸载）' }
    }
}

# ---------- 4. 删除本次新建用户（名单已在 1.5 段算好） ----------
if (@($toDelete).Count -eq 0) {
    Log '没有需要删除的新建用户'
} else {
    Log ("将删除部署后新增的账号: " + ($toDelete -join ', '))
    foreach ($n in $toDelete) {
        Log "删除新建用户 $n..."
        if (Get-LocalUser -Name $n -ErrorAction SilentlyContinue) {
            Remove-LocalUser -Name $n -ErrorAction SilentlyContinue
            if (Get-LocalUser -Name $n -ErrorAction SilentlyContinue) { Log '  WARN: 删除失败，请手动处理' }
            else { Log '  已删除' }
        } else { Log '  已不存在' }
    }
}

# ---------- 5. 还原注册表（纯 cmdlet 快照库） ----------
$targets = [ordered]@{
    TerminalServer = $script:TsKey
    TermService    = 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService'
    RDPPolicy      = $script:RdpPolicyKey
    WinUpdateAU    = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
}
Reset-RegRestoreFailures
foreach ($k in $targets.Keys) {
    if (-not ($m.RegKeysExisted.PSObject.Properties.Name -contains $k)) { continue }
    if ($k -eq 'WinUpdateAU') {
        if (-not ($m.PSObject.Properties.Name -contains 'DisableWindowsUpdate')) { continue }
        if (-not $m.DisableWindowsUpdate) { continue }
    }
    $f = Join-Path $BackupPath "$k.json"
    $existedBefore = [bool]$m.RegKeysExisted.$k
    $r = Restore-RegSnapshot -OutFile $f -Path $targets[$k] -ExistedBefore $existedBefore
    Log ("  还原 {0}: {1}" -f $k, $r)
    if ($r -eq 'missing') { Log "  WARN: 找不到快照文件 $f" }
}
$regFails = Get-RegRestoreFailures
if ($regFails.Count -gt 0) {
    Log "  WARN: $($regFails.Count) 个注册表值没能写回（权限受限，通常是 ACL 只给 SYSTEM 的键）"
    foreach ($rf in @($regFails | Select-Object -First 10)) {
        Log ("    - {0} :: {1} —— {2}" -f $rf.Path, $rf.Value, $rf.Reason)
    }
    if ($regFails.Count -gt 10) { Log "    ...另有 $($regFails.Count - 10) 项，详见日志" }
}

# ---------- 6. 恢复 ini（仅兜底路径） ----------
if ($mode -ne 'rdpmulti') {
    $bak = Join-Path $BackupPath 'rdpwrap.ini.bak'
    if ($m.RdpWrapIniExisted -and (Test-Path $bak)) { Copy-Item $bak $script:RdpWrapIni -Force; Log 'ini 已还原副本' }
    elseif (-not $m.RdpWrapIniExisted) { Log '部署前无 ini（已随卸载移除）' }
}

# ---------- 7. 恢复服务启动类型（纯 cmdlet） ----------
if ($m.ServiceStartTypes) {
    Log '恢复服务启动类型...'
    $map = @{ 'Automatic'='Automatic'; 'Manual'='Manual'; 'Disabled'='Disabled'; 'Auto'='Automatic' }
    foreach ($p in $m.ServiceStartTypes.PSObject.Properties) {
        $svc = Get-Service -Name $p.Name -ErrorAction SilentlyContinue
        if (-not $svc) { continue }
        $target = $map[[string]$p.Value]
        if (-not $target) { continue }
        # 已经是目标值就跳过：受保护服务（waaSMedicSvc 等）对管理员也拒绝 Set-Service，
        # 明明值本来就对，硬设一次只会刷一条假 WARN。
        if ([string]$svc.StartType -eq $target) { Log ("  {0} 已是 {1}，跳过" -f $p.Name, $target); continue }
        try { Set-Service -Name $p.Name -StartupType $target -ErrorAction Stop; Log ("  {0} -> {1}" -f $p.Name, $target) }
        catch { Log "  WARN: $($p.Name) 恢复失败: $($_.Exception.Message)" }
    }
}

# ---------- 8. 删除本次新增的防火墙规则 ----------
if (-not $m.FirewallRuleExistedBefore) {
    Log '删除防火墙规则 RDP-3389-TCP...'
    Get-NetFirewallRule -DisplayName 'RDP-3389-TCP' -ErrorAction SilentlyContinue | Remove-NetFirewallRule -ErrorAction SilentlyContinue
    Log '已清理'
}

# ---------- 9. 重启 + 验证 ----------
Log '重启 TermService 并验证（同时清除内存补丁）...'
Stop-Service TermService -Force -ErrorAction SilentlyContinue
Start-Service TermService -ErrorAction SilentlyContinue
$deny = (Get-ItemProperty $script:TsKey -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections
$leftNames = @()
foreach ($n in $toDelete) { if (Get-LocalUser -Name $n -ErrorAction SilentlyContinue) { $leftNames += $n } }
$userLeft = if (@($toDelete).Count -eq 0) { '无新增账号需要删除' } elseif ($leftNames.Count -eq 0) { '已全部删除' } else { '仍残留: ' + ($leftNames -join ', ') }
Log '===== 还原结果 ====='
$denyVerdict = if ($null -eq $snapDeny) { '无基线可比' }
               elseif ([string]$snapDeny -eq [string]$deny) { '与部署前一致' }
               else { '与部署前不一致，需人工确认' }
Log "回滚目标快照: $(Split-Path $BackupPath -Leaf)（部署时间 $($m.TimestampFull)）"
Log "远程桌面开关: 当前 fDenyTSConnections=$deny / 快照记录=$(if ($null -eq $snapDeny) { '未记录' } else { $snapDeny }) —— $denyVerdict"
if ([string]$deny -eq '0' -and [string]$snapDeny -eq '0') {
    Log '  说明: 3389 仍监听是部署前的原始状态（该快照就是 RDP 已开时拍的），不是回滚失败。'
}
Log "TermService: $((Get-Service TermService -ErrorAction SilentlyContinue).Status)"
Log "rdpmulti 任务: $([bool](Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue))"
Log "RDP Wrapper 目录: $(Test-Path 'C:\Program Files\RDP Wrapper')"
Log "新增账号状态: $userLeft"

# 残留检测：如果某次部署没跑干净（比如被手改、或被一次失败的还原半途打断），
# 下一次部署的快照会把这份残留记成"部署前状态"，从此它就成了合法基线，
# 之后每次还原都会把它当原状保留下来。这里点出来，不擅自删。
if ($mode -eq 'rdpmulti' -and -not (Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue)) {
    $mi = (Get-ItemProperty $script:RdpPolicyKey -Name MaxInstanceCount -ErrorAction SilentlyContinue).MaxInstanceCount
    if ($null -ne $mi) {
        $wasDeployValue = ($m.PSObject.Properties.Name -contains 'MaxSessions') -and ([string]$m.MaxSessions -eq [string]$mi)
        Log ("WARN: 多会话策略 MaxInstanceCount={0} 仍存在（位于 {1}）。" -f $mi, $script:RdpPolicyKey)
        if ($wasDeployValue) {
            Log '  这很可能不是部署前的原状，而是上一轮部署写进去的残留被记进了快照基线。'
            Log '  补丁任务已注销、fSingleSessionPerUser 已回 1，该值不影响功能；要彻底清掉见下一条命令。'
        } else {
            Log '  与本次快照记录的部署值不同，可能是你自己设的，按需处理。'
        }
        Log ("  清理命令: Remove-ItemProperty -Path '{0}' -Name MaxInstanceCount" -f $script:RdpPolicyKey)
    }
}

if ($regFails.Count -eq 0) {
    Log "RESULT: RESTORED —— 还原完成（模式 $mode），建议重启一次电脑。"
} else {
    # 权限受限的键没写回，但系统功能层面已还原；如实标注，不谎报成功也不谎报失败。
    Log "RESULT: RESTORED_PARTIAL —— 主体已还原（模式 $mode），$($regFails.Count) 个受保护注册表值未能写回，见上方明细；建议重启一次电脑。"
}
Log "日志: $log"
