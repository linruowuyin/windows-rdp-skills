<#
.SYNOPSIS
    Windows 多用户远程桌面——只读状态体检（主路径 rdpmulti 与兜底 rdpwrap 都认）。
.DESCRIPTION
    识别当前部署模式，再按模式检查：rdpmulti 看开机任务/计划/内存补丁是否生效；
    rdpwrap 看 ServiceDll 指向与 ini 是否含本机二进制版本段。仅读取，不修改任何设置。
    输出 RESULT: HEALTHY / DEGRADED。
#>
[CmdletBinding()]
param()

$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')

Write-Host "===== 远程桌面状态体检（只读） =====" -ForegroundColor Cyan

$issues = @()
$mode = Get-RdpMode
$dll = Get-TermsrvInfo

# ---------- 系统与 dll ----------
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
if ($os) { Write-Host ("[系统] " + $os.Caption + " " + $os.Version + " build " + $os.BuildNumber) }
Write-Host ("[termsrv.dll] 资源版本 " + $dll.ResourceVersion + " / 二进制版本 " + $dll.BinaryVersion + "（ini 按后者索引）")
Write-Host ("[部署模式] " + $mode)

# ---------- 通用项 ----------
$deny = (Get-ItemProperty $script:TsKey -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections
if ($deny -eq 0) { $denyText = '允许连接 (0)' } elseif ($deny -eq 1) { $denyText = '拒绝连接 (1)' } else { $denyText = '未设置或读取失败' }
Write-Host ("[远程桌面开关] fDenyTSConnections = $deny -> $denyText")
if ($deny -ne 0) { $issues += '远程桌面被关闭' }

$svc = Get-Service -Name TermService -ErrorAction SilentlyContinue
if ($svc) {
    Write-Host ("[TermService] " + $svc.Status + "  启动类型: " + $svc.StartType)
    if ($svc.Status -ne 'Running') { $issues += 'TermService 未运行' }
} else { Write-Host '[TermService] 未找到'; $issues += 'TermService 不存在' }

$listen = Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction SilentlyContinue
if ($listen) { Write-Host ("[3389 监听] 已监听 (" + @($listen).Count + " 项)") }
else { Write-Host '[3389 监听] 未监听' -ForegroundColor Yellow; $issues += '3389 未监听' }

$max = (Get-ItemProperty -Path $script:RdpPolicyKey -Name MaxInstanceCount -ErrorAction SilentlyContinue).MaxInstanceCount
$single = (Get-ItemProperty -Path $script:RdpPolicyKey -Name fSingleSessionPerUser -ErrorAction SilentlyContinue).fSingleSessionPerUser
$maxText = '未配置'; if ($null -ne $max) { $maxText = [string]$max }
$singleText = '未配置'; if ($null -ne $single) { $singleText = ([string]$single) + ' (1=每用户单会话)' }
Write-Host ("[连接数上限 MaxInstanceCount] " + $maxText)
Write-Host ("[单会话限制 fSingleSessionPerUser] " + $singleText)

# ---------- 按模式检查 ----------
if ($mode -eq 'rdpmulti') {
    $st = Get-RdpMultiState
    Write-Host '[rdpmulti] 内存热补丁（不改磁盘系统文件）'
    if ($st.TaskExists) {
        Write-Host ("  开机任务 $($script:RdpMultiTaskName): 已注册，上次结果 $($st.TaskResult)（0=成功）")
        if ($st.TaskResult -ne 0) { $issues += "开机任务上次失败($($st.TaskResult))" }
    } else {
        # 普通用户枚举不到 SYSTEM 任务，「看不到」不等于「不存在」。
        # 不判缺失——否则部署成功也会显示 DEGRADED，和体检/自愈的结论打架。
        if (Test-IsAdmin) {
            Write-Host ("  开机任务 $($script:RdpMultiTaskName): 缺失，重启后补丁不会自动恢复") -ForegroundColor Yellow
            $issues += '开机任务缺失'
        } else {
            Write-Host ("  开机任务 $($script:RdpMultiTaskName): 无法确认（普通权限看不到系统任务，需管理员）") -ForegroundColor DarkGray
        }
    }
    if ($st.PlanExists) {
        Write-Host ("  补丁计划: $($script:RdpMultiPlanPath)（build $($st.PlanBuild)）")
        if ($st.PlanStale) { Write-Host '  计划与当前 dll 不匹配（dll 已被更新）' -ForegroundColor Yellow; $issues += '计划过期' }
    } else {
        Write-Host '  补丁计划: 缺失' -ForegroundColor Yellow
        $issues += '计划缺失'
    }
    $applied = Test-RdpMultiApplied -Exe (Join-Path $skillRoot 'assets\rdpmulti\rdpmulti.exe')
    if ($null -eq $applied) {
        # 非管理员必然无法判定（要读进程内存）。这是「信息缺一项」，不是「机器有问题」，
        # 不能算进 issues——否则普通权限下永远 DEGRADED。
        Write-Host '  内存补丁状态: 需管理员才能确认（check 要读 TermService 进程内存）' -ForegroundColor DarkGray
    } elseif ($applied) {
        Write-Host '  内存补丁状态: 已生效' -ForegroundColor Green
    } else {
        Write-Host '  内存补丁状态: 未生效（TermService 重启后会丢，执行 reapply-patch）' -ForegroundColor Red
        $issues += '补丁未生效'
    }
} elseif ($mode -eq 'rdpwrap') {
    $svcDll = (Get-ItemProperty $script:TermSvcParamsKey -Name ServiceDll -ErrorAction SilentlyContinue).ServiceDll
    Write-Host ("[rdpwrap] ServiceDll = " + $svcDll)
    if (Test-Path $script:RdpWrapIni) {
        $iniText = Get-Content $script:RdpWrapIni -Raw -Encoding UTF8
        $item = Get-Item $script:RdpWrapIni
        Write-Host ("  ini: 存在，最后修改 " + $item.LastWriteTime.ToString('yyyy-MM-dd'))
        if (Test-IniSection -IniText $iniText -Version $dll.BinaryVersion -RequireOffsets) {
            Write-Host ("  ini 含 [$($dll.BinaryVersion)] 且带偏移：是") -ForegroundColor Green
        } else {
            Write-Host ("  ini 不含 [$($dll.BinaryVersion)] 的完整段：需 resolve_ini.ps1 生成") -ForegroundColor Red
            $issues += 'ini 不匹配本机 dll'
        }
    } else {
        Write-Host '  ini: 缺失' -ForegroundColor Yellow
        $issues += 'ini 缺失'
    }
} else {
    Write-Host '[未部署] 既没有 rdpmulti 任务，也没有 RDP Wrapper（ServiceDll 指向系统原文件）'
    $issues += '未部署多用户方案'
}

# ---------- 隐藏用户 ----------
$hideKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
$hidden = Get-Item -Path $hideKey -ErrorAction SilentlyContinue
if ($hidden) {
    $names = ($hidden.GetValueNames() | ForEach-Object { $_ + '=' + $hidden.GetValue($_) }) -join ', '
    Write-Host ("[隐藏用户 UserList] " + $names)
} else { Write-Host '[隐藏用户 UserList] 无此键' }

Write-Host '===== 体检结束（未修改任何设置） =====' -ForegroundColor Cyan
if ($issues.Count -eq 0) { Write-Host 'RESULT: HEALTHY' -ForegroundColor Green }
else { Write-Host ('RESULT: DEGRADED —— ' + ($issues -join '；')) -ForegroundColor Yellow }
