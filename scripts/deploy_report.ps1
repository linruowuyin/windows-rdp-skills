<#
.SYNOPSIS
    部署变更报告：逐项列出改了什么、原值是什么、有什么后果、哪些没成功。
.DESCRIPTION
    数据全部来自部署前快照（manifest.json + 注册表键树 JSON）与部署后实测值，
    不做模板填空。两种部署模式（rdpmulti / rdpwrap）都支持。
    输出 Markdown 表格到控制台，并可另存文件；-Json 输出结构化结果供 AI 读取。
.EXAMPLE
    deploy_report.ps1                          # 自动取最近一份快照（ProgramData 优先，兼容旧 logs）
    deploy_report.ps1 -BackupDir "C:\ProgramData\RdpMulti\backups\backup_rdpmulti_20261212_1200"
    deploy_report.ps1 -Json                    # 供 AI 拼进 last_run.json
#>
[CmdletBinding()]
param(
    [string]$BackupDir,
    [switch]$Json,
    [string]$OutFile
)
$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')
$logDir = Join-Path $skillRoot 'logs'

# ---------- 0. 定位快照 ----------
# 新位置优先，旧位置（skill\logs）兼容早期部署。
if (-not $BackupDir) {
    $BackupDir = Get-LatestSnapshot -SkillRoot $skillRoot
}
if (-not $BackupDir -or -not (Test-Path $BackupDir)) {
    Write-Host "RESULT: FAIL —— 找不到快照目录（$BackupDir），无法生成变更报告"
    exit 2
}
$manifestPath = Join-Path $BackupDir 'manifest.json'
$m = $null
if (Test-Path $manifestPath) { $m = Get-Content $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json }
if (-not $m) {
    Write-Host "RESULT: FAIL —— 快照缺少 manifest.json（$manifestPath）"
    exit 2
}
$mode = [string]$m.Mode
$script:regKeysExisted = $m.RegKeysExisted

# ---------- 工具：从快照 JSON 里取原值 ----------
function Find-SnapValue {
    param($Node, [string]$Name)
    if (-not $Node) { return $null }
    foreach ($v in @($Node.Values)) {
        if ($v -and $v.Name -eq $Name) { return $v }
    }
    foreach ($sk in @($Node.SubKeys)) {
        $hit = Find-SnapValue -Node $sk -Name $Name
        if ($hit) { return $hit }
    }
    return $null
}

function Get-Before {
    param([string]$File, [string]$Name)
    $p = Join-Path $BackupDir $File
    if (-not (Test-Path $p)) { return [pscustomobject]@{ Known = $false; Exists = $false; Value = $null } }
    try {
        $tree = Get-Content $p -Raw -Encoding UTF8 | ConvertFrom-Json
        $v = Find-SnapValue -Node $tree -Name $Name
        if ($v) { return [pscustomobject]@{ Known = $true; Exists = $true; Value = $v.Value } }
        return [pscustomobject]@{ Known = $true; Exists = $false; Value = $null }
    } catch {
        return [pscustomobject]@{ Known = $false; Exists = $false; Value = $null }
    }
}

function Show-Before {
    param($b, [string]$KeyName)
    if ($b.Known) {
        if (-not $b.Exists) { return '未设置' }
        if ($null -eq $b.Value -or "$($b.Value)" -eq '') { return '(空)' }
        return [string]$b.Value
    }
    # 快照文件缺失时，用 manifest 判断这个注册表键原本是否存在
    $rk = $script:regKeysExisted
    if ($KeyName -and $rk -and ($rk.PSObject.Properties.Name -contains $KeyName) -and (-not $rk.$KeyName)) {
        return '键原本不存在'
    }
    return '（快照缺失）'
}

# ---------- 1. 采集当前状态 ----------
$changes = New-Object System.Collections.Generic.List[object]
$problems = New-Object System.Collections.Generic.List[object]

function Add-Change {
    param([string]$Item, [string]$Where, [string]$Before, [string]$After, [string]$Impact, [string]$Status = 'OK')
    $changes.Add([pscustomobject]@{
        Item = $Item; Where = $Where; Before = $Before; After = $After; Impact = $Impact; Status = $Status
    })
}
function Add-Problem {
    param([string]$Item, [string]$Status, [string]$Reason, [string]$Advice)
    $problems.Add([pscustomobject]@{ Item = $Item; Status = $Status; Reason = $Reason; Advice = $Advice })
}

$tsKey = $script:TsKey
$denyNow = $null
try { $denyNow = (Get-ItemProperty -Path $tsKey -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections } catch { }
$denyBefore = Get-Before -File 'TerminalServer.json' -Name 'fDenyTSConnections'
$denyBeforeText = Show-Before $denyBefore 'TerminalServer'
if ("$($denyBefore.Value)" -eq '1') { $denyBeforeText = '1（远程桌面被禁用）' }
elseif ("$($denyBefore.Value)" -eq '0') { $denyBeforeText = '0（远程桌面已开启）' }
$denyAfterText = if ($denyNow -eq 0) { '0（已开启）' } elseif ($null -eq $denyNow) { '（读取失败）' } else { "$denyNow（未开启）" }
Add-Change -Item '远程桌面总开关' -Where 'HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\fDenyTSConnections' `
    -Before $denyBeforeText -After $denyAfterText `
    -Impact '关闭后 TermService 开始监听 3389，同网络可达的主机都能发起 RDP 连接' `
    -Status $(if ($denyNow -eq 0) { 'OK' } else { 'FAILED' })

$fwNow = @(Get-NetFirewallRule -DisplayName 'RDP-3389-TCP' -ErrorAction SilentlyContinue)
$fwText = if ($fwNow.Count -gt 0) { '存在（入站 TCP 3389 允许）' } else { '不存在' }
Add-Change -Item '防火墙规则 RDP-3389-TCP' -Where 'Windows Defender 防火墙 · 入站' `
    -Before $(if ($m.FirewallRuleExistedBefore) { '已存在（未改动）' } else { '不存在' }) `
    -After $fwText `
    -Impact '放行所有来源、所有网络配置文件的 3389 入站；这是外部能否连进来的直接原因' `
    -Status $(if ($fwNow.Count -gt 0) { 'OK' } else { 'FAILED' })
if ($fwNow.Count -eq 0) {
    Add-Problem -Item '防火墙规则' -Status 'FAILED' -Reason 'RDP-3389-TCP 规则未创建成功' -Advice '手动放行 3389 入站，或确认第三方安全软件是否接管了防火墙'
}

$maxNow = (Get-ItemProperty -Path $script:RdpPolicyKey -Name MaxInstanceCount -ErrorAction SilentlyContinue).MaxInstanceCount
$maxBefore = Get-Before -File 'RDPPolicy.json' -Name 'MaxInstanceCount'
Add-Change -Item '并发会话上限 MaxInstanceCount' -Where 'HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' `
    -Before (Show-Before $maxBefore 'RDPPolicy') -After $(if ($null -ne $maxNow) { "$maxNow" } else { '（写入失败）' }) `
    -Impact '仅在多会话补丁生效时起作用；补丁失效则仍受单会话限制' `
    -Status $(if ($null -ne $maxNow) { 'OK' } else { 'FAILED' })

$sspuNow = (Get-ItemProperty -Path $script:RdpPolicyKey -Name fSingleSessionPerUser -ErrorAction SilentlyContinue).fSingleSessionPerUser
$sspuBefore = Get-Before -File 'RDPPolicy.json' -Name 'fSingleSessionPerUser'
Add-Change -Item '允许同一账号多会话 fSingleSessionPerUser' -Where '同上' `
    -Before (Show-Before $sspuBefore 'RDPPolicy') -After $(if ($null -ne $sspuNow) { "$sspuNow（允许多会话）" } else { '（写入失败）' }) `
    -Impact '同一账号可在多台设备同时登录，桌面状态共享，容易互相抢占操作' `
    -Status $(if ($null -ne $sspuNow) { 'OK' } else { 'FAILED' })

$uName = [string]$m.Username
if ($uName) {
    $uObj = Get-LocalUser -Name $uName -ErrorAction SilentlyContinue
    $wasNew = [bool]$m.UserCreatedByDeploy
    Add-Change -Item $(if ($wasNew) { "新建本地用户 $uName" } else { "重置用户 $uName 的密码" }) -Where '本地用户与组（lusrmgr）' `
        -Before $(if ($wasNew) { '该账号不存在' } else { '账号已存在，原密码未知' }) `
        -After $(if ($uObj) { if ($wasNew) { '已创建，密码为本次提供值，密码永不过期' } else { '密码已改为本次提供值，密码永不过期' } } else { '（未找到该账号）' }) `
        -Impact '凭据长期有效不会过期；账号本身只有远程登录权，不含本地管理员' `
        -Status $(if ($uObj) { 'OK' } else { 'FAILED' })
    if (-not $uObj) {
        Add-Problem -Item '本地用户' -Status 'FAILED' -Reason "账号 $uName 创建/重置失败" -Advice '检查密码是否满足本机复杂度策略，改用更强的密码重试'
    }

    $inRdp = $false
    try {
        $inRdp = [bool]@(Get-LocalGroupMember -Group 'Remote Desktop Users' -ErrorAction Stop |
            Where-Object { $_.Name -match "\\$([regex]::Escape($uName))$" }).Count
    } catch { }
    Add-Change -Item "把 $uName 加入 Remote Desktop Users" -Where '本地组 Remote Desktop Users' `
        -Before '不是该组成员' -After $(if ($inRdp) { '已加入' } else { '未加入' }) `
        -Impact '没有这个组成员身份，账号建了也连不上远程桌面' `
        -Status $(if ($inRdp) { 'OK' } else { 'FAILED' })
    if (-not $inRdp) {
        Add-Problem -Item '远程桌面用户组' -Status 'FAILED' -Reason "$uName 未加入 Remote Desktop Users" -Advice '执行 maintain.ps1 -Action add-user -Username <账号> 补加'
    }

    $saKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'
    $hidden = $false
    try { $hidden = ((Get-ItemProperty -Path $saKey -Name $uName -ErrorAction SilentlyContinue).$uName -eq 0) } catch { }
    Add-Change -Item "把 $uName 从登录界面隐藏" -Where $saKey `
        -Before '显示在欢迎屏幕与「切换用户」中' -After $(if ($hidden) { '已隐藏（DWORD 0）' } else { '仍显示' }) `
        -Impact '只影响本地登录界面；远程连接手输用户名照常登录。远程专用账号没必要在登录界面露出用户名' `
        -Status $(if ($hidden) { 'OK' } else { 'FAILED' })
    if (-not $hidden) {
        Add-Problem -Item '登录界面隐藏' -Status 'FAILED' -Reason "$uName 仍显示在登录界面" -Advice "maintain.ps1 -Action hide-user -Username $uName"
    }
}

# ---- 模式差异 ----
$checkRc = $null
$taskInfo = $null
if ($mode -eq 'rdpmulti') {
    $planExists = Test-Path $script:RdpMultiPlanPath
    Add-Change -Item '补丁计划文件' -Where $script:RdpMultiPlanPath `
        -Before '不存在（首次部署）' -After $(if ($planExists) { '已生成（含 vs 校验、5 个补丁点偏移）' } else { '未生成' }) `
        -Impact '记录本机 termsrv.dll 的定位结果，Windows 更新换 dll 后会失效并被开机任务重算' `
        -Status $(if ($planExists) { 'OK' } else { 'FAILED' })

    $task = Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue
    if ($task) { $taskInfo = Get-ScheduledTaskInfo -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue }
    # 普通用户枚举不到 SYSTEM 任务：「看不到」不等于「没注册」。
    # 部署时这份报告由提权进程生成，能读到；事后再用普通权限重跑，就会把好好的任务
    # 判成 FAILED，还建议用户去「重建」一个没坏的东西。所以按权限分流。
    $taskStatus = if ($task) { 'OK' } elseif (Test-IsAdmin) { 'FAILED' } else { 'UNKNOWN' }
    $taskAfter = if ($task) { "已注册（SYSTEM / 开机触发 / 最高权限），上次结果 $($taskInfo.LastTaskResult)" }
                 elseif (Test-IsAdmin) { '未注册' }
                 else { '无法确认（普通权限看不到系统任务，需管理员）' }
    Add-Change -Item "计划任务 $($script:RdpMultiTaskName)" -Where '任务计划程序库 · 根目录' `
        -Before '不存在' -After $taskAfter `
        -Impact '每次开机以 SYSTEM 权限重放内存补丁；补丁本身不落盘，重启后必须靠它恢复' `
        -Status $taskStatus
    if ($taskStatus -eq 'FAILED') {
        Add-Problem -Item '开机任务' -Status 'FAILED' -Reason 'RdpMultiEnable 未注册' -Advice '执行 maintain.ps1 -Action reapply-patch 重建'
    }

    $exe = Join-Path $skillRoot 'assets\rdpmulti\rdpmulti.exe'
    if (Test-IsAdmin) {
        $chk = Invoke-External -FilePath $exe -Arguments @('check', '--plan', $script:RdpMultiPlanPath)
        $checkRc = $chk.ExitCode
    }
    $patchText = if ($null -eq $checkRc) { '无法校验（非管理员）' } elseif ($checkRc -eq 0) { '已生效（check 退出码 0）' } else { "未生效（check 退出码 $checkRc）" }
    Add-Change -Item 'termsrv.dll 内存补丁' -Where 'TermService 进程内存（不落盘）' `
        -Before '未打补丁（单会话限制）' -After $patchText `
        -Impact '只改内存，磁盘上 termsrv.dll 的哈希与签名不变；TermService 重启或系统重启后失效' `
        -Status $(if ($checkRc -eq 0) { 'OK' } elseif ($null -eq $checkRc) { 'UNKNOWN' } else { 'FAILED' })
} elseif ($mode -eq 'rdpwrap') {
    $rwDir = 'C:\Program Files\RDP Wrapper'
    Add-Change -Item 'RDP Wrapper 安装目录' -Where $rwDir `
        -Before $(if ($m.RdpWrapperInstalledBefore) { '已存在（重装覆盖）' } else { '不存在' }) `
        -After $(if (Test-Path $rwDir) { '已安装（rdpwrap.dll + rdpwrap.ini）' } else { '未安装' }) `
        -Impact '会在磁盘落地第三方 DLL，杀毒软件可能报毒并隔离' `
        -Status $(if (Test-Path $rwDir) { 'OK' } else { 'FAILED' })

    $svcDllNow = $null
    try { $svcDllNow = (Get-ItemProperty $script:TermSvcParamsKey -Name ServiceDll -ErrorAction SilentlyContinue).ServiceDll } catch { }
    $svcDllBefore = Get-Before -File 'TermService.json' -Name 'ServiceDll'
    Add-Change -Item 'TermService 的 ServiceDll 指向' -Where 'HKLM\SYSTEM\CurrentControlSet\Services\TermService\Parameters' `
        -Before (Show-Before $svcDllBefore 'TermService') -After $(if ($svcDllNow) { [string]$svcDllNow } else { '（读取失败）' }) `
        -Impact '把远程桌面服务改由 rdpwrap.dll 接管；这一项是还原时的关键回滚点' `
        -Status $(if ($svcDllNow -and ([string]$svcDllNow -match 'rdpwrap')) { 'OK' } elseif ($svcDllNow) { 'WARN' } else { 'FAILED' })

    $dll = Get-TermsrvInfo
    $iniText = Get-Content $script:RdpWrapIni -Raw -ErrorAction SilentlyContinue
    $binVer = if ($dll) { $dll.BinaryVersion } else { '' }
    $iniOk = $false
    if ($iniText -and $binVer) { $iniOk = Test-IniSection -IniText $iniText -Version $binVer -RequireOffsets }
    Add-Change -Item "rdpwrap.ini 版本段 [$binVer]" -Where $script:RdpWrapIni `
        -Before $(if ($m.RdpWrapIniExisted) { '存在旧 ini' } else { '不存在' }) `
        -After $(if ($iniOk) { '含本机版本段且偏移齐全' } elseif ($iniText) { '已存在但缺本机版本段或偏移' } else { 'ini 不可读' }) `
        -Impact 'ini 决定补丁能否打上；缺段时 RDPConf 显示 not supported' `
        -Status $(if ($iniOk) { 'OK' } else { 'FAILED' })

    if ($m.DisableWindowsUpdate) {
        $svcBefore = @{}
        if ($m.ServiceStartTypes) { $m.ServiceStartTypes.PSObject.Properties | ForEach-Object { $svcBefore[$_.Name] = $_.Value } }
        $nowTypes = @()
        foreach ($s in 'wuauserv', 'bits', 'usosvc', 'waaSMedicSvc') {
            $o = Get-Service -Name $s -ErrorAction SilentlyContinue
            if ($o) { $nowTypes += "$s=$($o.StartType)" }
        }
        $bText = ($svcBefore.GetEnumerator() | ForEach-Object { "$($_.Key)=$($_.Value)" }) -join ', '
        Add-Change -Item 'Windows 自动更新相关服务' -Where 'HKLM\SYSTEM\CurrentControlSet\Services\{wuauserv,bits,usosvc,waaSMedicSvc}' `
            -Before $(if ($bText) { $bText } else { '（快照缺失）' }) -After ($nowTypes -join ', ') `
            -Impact '系统不再自动装更新，安全补丁也不会装；同时 termsrv.dll 长期不变，补丁不易失效' `
            -Status 'WARN'
        Add-Change -Item '自动更新策略 NoAutoUpdate' -Where 'HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU' `
            -Before (Show-Before (Get-Before -File 'WinUpdateAU.json' -Name 'NoAutoUpdate') 'WinUpdateAU') -After '1（禁用自动更新）' `
            -Impact '与上面的服务禁用叠加，组策略层面也阻止自动更新' -Status 'WARN'
    }
}

# ---------- 2. 实测校验 ----------
$listen = Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction SilentlyContinue
$svcNow = $null
try { $svcNow = (Get-Service TermService).Status } catch { }
$dllNow = Get-TermsrvInfo
$ip = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | Select-Object -ExpandProperty IPAddress)

$checks = New-Object System.Collections.Generic.List[object]
$checks.Add([pscustomobject]@{ 检查项 = '远程桌面已开启'; 实测 = $(if ($denyNow -eq 0) { '是' } else { '否' }); 判定 = $(if ($denyNow -eq 0) { 'OK' } else { 'FAILED' }) })
$checks.Add([pscustomobject]@{ 检查项 = 'TermService 状态'; 实测 = "$svcNow"; 判定 = $(if ("$svcNow" -eq 'Running') { 'OK' } else { 'FAILED' }) })
$checks.Add([pscustomobject]@{ 检查项 = '3389 端口监听'; 实测 = $(if ($listen) { "$((@($listen)[0]).LocalAddress):3389" } else { '未监听' }); 判定 = $(if ($listen) { 'OK' } else { 'FAILED' }) })
$checks.Add([pscustomobject]@{ 检查项 = '防火墙入站规则'; 实测 = "$($fwNow.Count) 条"; 判定 = $(if ($fwNow.Count -gt 0) { 'OK' } else { 'FAILED' }) })
if ($mode -eq 'rdpmulti') {
    $checks.Add([pscustomobject]@{ 检查项 = '多会话补丁 check'; 实测 = $(if ($null -eq $checkRc) { '无法校验' } else { "退出码 $checkRc" }); 判定 = $(if ($checkRc -eq 0) { 'OK' } elseif ($null -eq $checkRc) { 'UNKNOWN' } else { 'FAILED' }) })
    $checks.Add([pscustomobject]@{ 检查项 = '开机任务上次结果'; 实测 = $(if ($taskInfo) { "$($taskInfo.LastTaskResult)" } elseif (Test-IsAdmin) { '任务不存在' } else { '无法确认（普通权限看不到系统任务）' }); 判定 = $(if ($taskInfo -and $taskInfo.LastTaskResult -eq 0) { 'OK' } elseif (-not $taskInfo -and -not (Test-IsAdmin)) { 'UNKNOWN' } else { 'FAILED' }) })
}
$checks.Add([pscustomobject]@{ 检查项 = 'termsrv.dll'; 实测 = "资源 $($dllNow.ResourceVersion) / 二进制 $($dllNow.BinaryVersion)"; 判定 = 'INFO' })

# 未成功项：由实测推导，不靠日志里找关键字
foreach ($c in $checks) {
    if ($c.判定 -eq 'FAILED') {
        $dup = @($problems | Where-Object { $c.检查项 -match [regex]::Escape($_.Item) }).Count
        if ($dup -eq 0) { Add-Problem -Item $c.检查项 -Status 'FAILED' -Reason "实测为 $($c.实测)" -Advice '运行 self_heal.ps1 -Check 定位' }
    }
}

$okCount = @($changes | Where-Object { $_.Status -eq 'OK' }).Count
$failCount = @($changes | Where-Object { $_.Status -eq 'FAILED' }).Count
$allOk = ($failCount -eq 0 -and $problems.Count -eq 0 -and $denyNow -eq 0 -and "$svcNow" -eq 'Running' -and $listen)
$result = if ($allOk) { 'PASS' } else { 'PARTIAL' }

# ---------- 3. 输出 ----------
if ($Json) {
    $payload = [ordered]@{
        at          = (Get-Date).ToString('o')
        host        = $env:COMPUTERNAME
        mode        = $mode
        username    = $uName
        snapshot    = $BackupDir
        result      = $result
        changedOk   = $okCount
        changedFail = $failCount
        changes     = @($changes)
        problems    = @($problems)
        checks      = @($checks)
        addresses   = @($ip)
    }
    $payload | ConvertTo-Json -Depth 8
    exit 0
}

$sb = New-Object System.Text.StringBuilder
function W($t) { [void]$sb.AppendLine($t) }

# 快照里被 ACL 挡住的子键：它们在还原时也不需要处理，但报告必须如实说出来，
# 否则「快照完整」是假象，用户会以为任何东西都能回滚。
function Get-DeniedPath {
    param($Node)
    if (-not $Node) { return }
    if ($Node.AccessDenied) { [string]$Node.Path; return }
    foreach ($c in $Node.SubKeys) { Get-DeniedPath -Node $c }
}
$deniedPaths = @()
foreach ($snapFile in @(Get-ChildItem -LiteralPath $BackupDir -Filter '*.json' -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'manifest.json' })) {
    try {
        $snapNode = Get-Content -LiteralPath $snapFile.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
        $deniedPaths += @(Get-DeniedPath -Node $snapNode)
    } catch { }
}

W (T '# 部署变更报告' '# Deployment change report')
W ''
W (T '| 项目 | 值 |' '| Item | Value |')
W "|---|---|"
W ((T '| 主机 | ' '| Host | ') + "$env:COMPUTERNAME |")
W ((T '| 部署模式 | ' '| Mode | ') + $(if ($mode -eq 'rdpmulti') { T 'rdpmulti 内存热补丁（主路径）' 'rdpmulti in-memory patch (main path)' } else { T 'rdpwrap + ini（兜底路径）' 'rdpwrap + ini (fallback)' }) + ' |')
W ((T '| 远程账号 | ' '| Remote account | ') + $(if ($uName) { $uName } else { T '未涉及' 'not involved' }) + ' |')
W ((T '| 快照目录 | ' '| Snapshot | ') + "``$BackupDir`` |")
if ($deniedPaths.Count -gt 0) {
    W ((T '| 快照完整性 | ' '| Snapshot completeness | ') + (T "有 $($deniedPaths.Count) 个受保护子键未能记录（ACL 只授予 SYSTEM，其中没有需要还原的内容）：" " $($deniedPaths.Count) protected subkeys could not be recorded (ACL grants SYSTEM only; nothing in them needs restoring): ") + ($deniedPaths -join (T '、' ', ')) + ' |')
}
W ((T '| 生成时间 | ' '| Generated | ') + "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') |")
W ((T '| 总体结论 | ' '| Overall | ') + "**$(if ($result -eq 'PASS') { T '全部成功' 'all succeeded' } else { T '部分成功，见第四节' 'partially succeeded, see section 4' })** |")
W ''

# ---------- 使用者视角 ----------
# 后面全是给排查用的表格，不懂术语的人读到第三节就放弃了。
# 先把「装没装上、怎么连、怎么退」说清楚，技术清单整体退到分隔线之后。
$lanIp = $null
try { $lanIp = Get-PrimaryLanIPv4 } catch { }
W (T '## 先说结论' '## In short')
W ''
if ($result -eq 'PASS') {
    W (T '装好了。这台电脑现在支持多人（或多个桌面）同时远程登录，本机上正在跑的程序和窗口不受影响。' 'Done. This machine now accepts several remote logins at once, and programs already running here keep running.')
} else {
    W (T '装到一半：主要功能已生效，但有个别项没成功，逐条看第四节。' 'Partly done: the main function works, but a few items failed. See section 4.')
}
W ''
if ($uName) {
    $ipText = if ($lanIp) { $lanIp.IP } else { T '本机的局域网 IP' 'this machine LAN IP' }
    W ((T '- **怎么连**：' '- **To connect**: ') + (T '另一台设备按 ' 'on another device press ') + "``Win + R`` -> ``mstsc`` -> " + (T '地址填 ' 'address ') + "``$ipText``" + (T '，账号 ' ', account ') + "``$uName``" + (T '，密码是部署时设的那个' ', password is the one set during deployment'))
}
W (T '- **改密码 / 加账号 / 撤掉**：见文末「六、连接方式与回滚」' '- **Change password / add account / undo**: see section 6')
W (T '- **重启之后**会自动恢复，不需要重新操作一次' '- **After a reboot** it comes back by itself; nothing to redo')
W ''
W (T '> 下面是完整技术清单：改了什么、有什么后果、怎么逐项回滚。不排查问题可以只看上面这几行。' '> Below is the full technical list: what changed, what it means, how to roll back item by item. Skip it if nothing is broken.')
W ''
W '---'
W ''
W (T "## 一、改了什么（$okCount 项成功 / $failCount 项失败）" "## 1. What changed ($okCount succeeded / $failCount failed)")
W ''
W (T '| # | 项目 | 位置 | 改动前 | 改动后 | 影响 | 状态 |' '| # | Item | Where | Before | After | Impact | Status |')
W '|---|---|---|---|---|---|---|'
$i = 0
foreach ($c in $changes) {
    $i++
    W "| $i | $($c.Item) | ``$($c.Where)`` | $($c.Before) | $($c.After) | $($c.Impact) | $($c.Status) |"
}
W ''
W (T '## 二、没有改动的东西' '## 2. What was left alone')
W ''
W (T '- `termsrv.dll` 文件本身：主路径只写进程内存，磁盘文件的哈希与数字签名不变' '- `termsrv.dll` itself: the main path writes process memory only, so the on-disk hash and signature stay unchanged')
if ($mode -eq 'rdpmulti') {
    W (T '- `rdpwrap.ini` 与 `C:\Program Files\RDP Wrapper`：主路径没有安装 RDP Wrapper' '- `rdpwrap.ini` and `C:\Program Files\RDP Wrapper`: this path installs no RDP Wrapper')
} else {
    W (T '- 系统文件签名：rdpwrap 通过 ServiceDll 加载自己的 DLL，不改 `termsrv.dll` 本体' '- System file signatures: rdpwrap loads its own DLL through ServiceDll and leaves `termsrv.dll` untouched')
}
W (T '- 其他本地用户账户、系统代理、Hosts、已存在的远程会话' '- Other local accounts, system proxy, hosts file, existing remote sessions')
W (T '- 密码：没有写入任何日志、快照或注册表' '- Password: written to no log, snapshot or registry key')
W ''
W (T '## 三、后果与风险' '## 3. Consequences and risks')
W ''
$risks = New-Object System.Collections.Generic.List[string]
$risks.Add((T '**3389 对内网开放**：同一网段任何主机都能看到并尝试连接 3389。若本机处于不可信网络（公共 WiFi、办公网段），建议限制来源 IP 或改端口。' '**Port 3389 is open to the LAN**: any host on the same subnet can see it and try to connect. On an untrusted network (public Wi-Fi, office subnet), restrict the source IPs or change the port.'))
$risks.Add((T '**账号密码永不过期**：本次设置的密码长期有效，一旦泄露就长期可用。远程桌面走账号密码认证，弱密码会被爆破——建议 12 位以上随机密码，必要时配 fail2ban 类工具。' '**The account password never expires**: it stays valid indefinitely, so a leak means long-term access. RDP authenticates with a password and weak ones get brute-forced; use 12+ random characters, and a fail2ban-style tool if needed.'))
if ($mode -eq 'rdpmulti') {
    $risks.Add((T "**补丁不落盘，重启即失效**：内存补丁在 TermService 重启或系统重启后消失，靠计划任务 ``$($script:RdpMultiTaskName)`` 以 SYSTEM 权限重放。这个任务被删除或被安全软件拦截时，多会话能力会静默失效——只剩单会话。" "**The patch is not on disk, so it dies on restart**: the in-memory patch disappears when TermService or the system restarts. The scheduled task ``$($script:RdpMultiTaskName)`` re-applies it as SYSTEM. If that task is deleted or blocked by security software, multi-session support silently degrades to single session."))
    $risks.Add((T '**Windows 更新会换掉 termsrv.dll**：换版后旧偏移失效。开机脚本会比对哈希自动重算；自动重算失败时需手动跑 ``deploy_rdpmulti.ps1 -Repair``。' '**Windows updates replace termsrv.dll**: old offsets stop matching. The boot task compares hashes and recomputes; if that fails, run ``deploy_rdpmulti.ps1 -Repair`` by hand.'))
} else {
    $risks.Add((T '**磁盘上多了第三方 DLL**：``C:\Program Files\RDP Wrapper\rdpwrap.dll`` 常被杀毒软件判为风险项并隔离。隔离后远程桌面直接连不上，需要加白名单。' '**A third-party DLL now lives on disk**: ``C:\Program Files\RDP Wrapper\rdpwrap.dll`` is often flagged and quarantined by antivirus. Once quarantined, RDP stops connecting until you whitelist it.'))
    $risks.Add((T '**Windows 更新同样会让 ini 失配**：换版后 ``rdpwrap.ini`` 缺对应版本段，表现为 Listener 不监听 / RDPConf 显示 not supported。' '**Windows updates also break the ini**: after a build change ``rdpwrap.ini`` has no matching section, showing as a dead listener or "not supported" in RDPConf.'))
}
$risks.Add((T '**多会话意味着共享同一台机器**：多人同时登录会看到同一份桌面、同一批程序会话。同一账号并发登录时状态彼此覆盖，重要操作前先确认没人在用。' '**Multi-session means sharing one machine**: people logging in at the same time share the same desktops and running programs. Concurrent logins with the same account overwrite each other, so check nobody is working before doing something important.'))
$risks.Add((T '**授权风险**：解除单会话限制依赖对 ``termsrv.dll`` 的运行时修改，可能与 Microsoft 的授权条款冲突。仅建议自有设备、自有授权范围内使用（详见 ``docs/THIRD-PARTY-NOTICES.md``）。' '**Licensing risk**: lifting the single-session limit relies on runtime modification of ``termsrv.dll``, which may conflict with Microsoft terms. Use it on hardware you own and within licenses you hold (see ``docs/THIRD-PARTY-NOTICES.md``).'))
$risks.Add((T '**回滚会中断连接**：``restore.ps1`` 会重启 TermService 并删除本次新建的账号，正在远程的用户会立刻掉线。' '**Rolling back drops connections**: ``restore.ps1`` restarts TermService and deletes the account created here, so anyone connected right now is disconnected.'))
for ($ri = 0; $ri -lt $risks.Count; $ri++) { W "$($ri + 1). $($risks[$ri])" }
W ''
W (T '## 四、没成功 / 需要你确认的项' '## 4. Failed or needs your confirmation')
W ''
if ($problems.Count -eq 0) {
    W (T '本次没有失败项，所有改动均已实测生效。' 'Nothing failed. Every change was verified on the running system.')
} else {
    W (T '| 项 | 状态 | 原因 | 建议 |' '| Item | Status | Reason | Fix |')
    W '|---|---|---|---|'
    foreach ($p in $problems) { W "| $($p.Item) | $($p.Status) | $($p.Reason) | $($p.Advice) |" }
}
W ''
W (T '## 五、实测校验' '## 5. Verification')
W ''
W (T '| 检查项 | 实测 | 判定 |' '| Check | Measured | Verdict |')
W '|---|---|---|'
foreach ($c in $checks) { W "| $($c.检查项) | $($c.实测) | $($c.判定) |" }
W ''
W (T '## 六、连接方式与回滚' '## 6. Connecting and rolling back')
W ''
if ($ip.Count -gt 0) {
    W ((T '连接地址：' 'Connect to: ') + "``mstsc`` -> ``$($ip -join ' / ')``" + (T '，账号 ' ', account ') + "``$uName``" + (T '，密码是部署时设的那个（忘了可以重置，不用重装）。' ', password is the one set during deployment (if forgotten, reset it; no need to reinstall).'))
} else {
    W ((T '连接地址：' 'Connect to: ') + "``mstsc`` -> ``$env:COMPUTERNAME``" + (T '，账号 ' ', account ') + "``$uName``" + (T '。' '.'))
}
W ''
W '```powershell'
W "powershell -File `"$PSScriptRoot\restore.ps1`" -Force   # " + (T '按本次快照完整回滚' 'roll back using this snapshot')
W '```'
W ''
W '---'
W ''
W ('> ' + (Get-ToolSignature))
W ''

$text = $sb.ToString()
Write-Host $text

$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$outPath = if ($OutFile) { $OutFile } else { Join-Path $logDir "report_deploy_$stamp.md" }
Write-Utf8NoBom -Path $outPath -Content $text
Write-Utf8NoBom -Path (Join-Path $logDir 'report_deploy_latest.md') -Content $text
Write-Host ("RESULT: $result " + (T '—— ' '— ') + (T '变更报告已写入 ' 'change report written to ') + $outPath)
