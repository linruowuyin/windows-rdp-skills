<#
.SYNOPSIS
    主部署路径：rdpmulti 内存热补丁，实现多用户远程桌面。
.DESCRIPTION
    执行顺序固定，不跳步、不提前建账号：
      1) 快照（任何改动之前）
      2) 关 Windows 更新（仅 -DisableWindowsUpdate 时）
      3) 开远程桌面 + 防火墙放行 3389
      4) 多会话策略（MaxInstanceCount / fSingleSessionPerUser）
      5) 定位补丁点（内置 PDB 离线优先）
      6) 注册 SYSTEM 开机任务并立即打补丁
      7) 校验补丁与监听 —— 通过之后才进入下一步
      8) 建远程账号并加组（本步缺账号信息时输出 NEED_ACCOUNT，不中断已完成的补丁）
      9) 生成变更报告

    补丁未通过校验就不会建账号：先能连、再给账号，避免建了用户却连不上的半成品状态。
.EXAMPLE
    deploy_rdpmulti.ps1 -Username rdpuser          # 密码走 $env:RDP_PASSWORD
    deploy_rdpmulti.ps1                            # 只打补丁，稍后再建账号（NEED_ACCOUNT）
    deploy_rdpmulti.ps1 -Repair                    # 补丁丢了/更新后重打
#>
[CmdletBinding()]
param(
    [string]$Username,
    [int]$MaxSessions = 10,
    [switch]$NoApply,
    [switch]$Repair,
    [switch]$DisableWindowsUpdate,
    [string]$InstallerPath,
    [string]$BundlePath
)
$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_snapshot.ps1')

$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$log = Join-Path $logDir "rdpmulti_$stamp.log"
function Log($m) { Write-SkillLog -Message $m -LogFile $log }

# 变更报告：从快照与实测值生成，失败不影响部署结论
function Invoke-DeployReport {
    param([string]$Dir)
    if (-not $Dir) { return }
    $rp = Join-Path $PSScriptRoot 'deploy_report.ps1'
    if (-not (Test-Path $rp)) { return }
    try { & $rp -BackupDir $Dir } catch { Log "变更报告生成失败：$($_.Exception.Message)" }
}

$exe   = Join-Path $skillRoot 'assets\rdpmulti\rdpmulti.exe'
$symDir = Join-Path $skillRoot 'assets\rdpmulti\sym'
$boot  = Join-Path $PSScriptRoot 'rdpmulti_boot.ps1'
$taskName = $script:RdpMultiTaskName
$planPath = $script:RdpMultiPlanPath

# ---------- 0. 权限 ----------
Clear-ProxyEnvDuplicates
if (-not (Test-IsAdmin)) {
    Write-Host (Get-AdminHint) -ForegroundColor Red
    exit 2
}
if (-not (Test-Path $exe)) { Log "FATAL: 找不到 rdpmulti.exe ($exe)"; exit 3 }
if (-not (Test-Path $boot)) { Log "FATAL: 找不到 rdpmulti_boot.ps1 ($boot)"; exit 3 }
Log "管理员权限 OK；rdpmulti 版本: $((Get-Item $exe).VersionInfo.FileVersion)"

# ---------- 1. 参数 ----------
# 只认环境变量，不提供 -Password：命令行参数会留在进程列表与 PowerShell 历史里，
# 同机其他账户能看到。这个入口从来没被真正传过（elevated_run 只传 -Username），
# 留着只是给误用留了条路。
$pwd = $env:RDP_PASSWORD
if ($Repair) {
    Log '维护模式：只重建计划并重放补丁，不改账号、不覆盖部署前快照'
} elseif (-not $Username) {
    Log '未提供账号：本轮只做补丁与环境准备，校验通过后输出 NEED_ACCOUNT，账号留到下一步建'
}

$backupDir = $null
if (-not $Repair) {
    # ---------- 2. 快照（任何改动之前） ----------
    $backupDir = Join-Path $script:RdpMultiBackupRoot "backup_rdpmulti_$stamp"
    # 快照是「尽力记录」：_snapshot.ps1 已对 SYSTEM-only 子键做了标记跳过，
    # 这里再兜一层——万一整个快照失败，必须留下 RESULT，否则上层只能判成 UNKNOWN。
    # 快照失败时尚未改动任何系统设置，可以直接重试。
    try {
        New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
        Log '创建部署前快照...'
        $targets = [ordered]@{
            TerminalServer   = $script:TsKey
            TermService      = 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService'
            RDPPolicy        = $script:RdpPolicyKey
            WinUpdateAU      = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
            SpecialAccounts  = $script:SpecialAccountsKey
        }
        $existed = @{}
        foreach ($k in $targets.Keys) {
            $f = Join-Path $backupDir "$k.json"
            $existed[$k] = Save-RegSnapshot -Path $targets[$k] -OutFile $f
        }
        Get-LocalUser | Select-Object Name,Enabled | Export-Csv "$backupDir\users_before.csv" -NoTypeInformation -Encoding UTF8
        $fwBefore = [bool](Get-NetFirewallRule -DisplayName 'RDP-3389-TCP' -ErrorAction SilentlyContinue)
        $svcTypes = @{}
        foreach ($s in @('TermService','wuauserv','bits','usosvc','waaSMedicSvc')) {
            $o = Get-Service -Name $s -ErrorAction SilentlyContinue
            if ($o) { $svcTypes[$s] = $o.StartType.ToString() }
        }
        $manifest = [ordered]@{
            Timestamp=$stamp; TimestampFull=(Get-Date).ToString('o'); Computer=$env:COMPUTERNAME
            Mode='rdpmulti'; Username=$Username; UserCreatedByDeploy=$null; AccountStage='pending'
            MaxSessions=$MaxSessions; RegKeysExisted=$existed; FirewallRuleExistedBefore=$fwBefore
            TaskName=$taskName; RegKeys=$targets; SnapshotEngine='cmdlet'
            DisableWindowsUpdate=[bool]$DisableWindowsUpdate; ServiceStartTypes=$svcTypes
            RdpWrapperInstalledBefore=[bool](Test-Path 'C:\Program Files\RDP Wrapper')
            RdpWrapIniExisted=[bool](Test-Path $script:RdpWrapIni)
        }
        Write-Utf8NoBom -Path "$backupDir\manifest.json" -Content ($manifest | ConvertTo-Json -Depth 10)
        Write-Utf8NoBom -Path (Join-Path $script:RdpMultiBackupRoot 'LATEST') -Content $backupDir
        Log "快照完成: $backupDir（密码未写入任何文件）"
    } catch {
        # 一个文件都没写成的目录就是垃圾：留着会被误当成"某次部署的快照"，
        # 而它没有 manifest，restore 选中它只会报"缺 manifest.json"。直接删掉。
        # 写成了部分文件的则保留（部分内容仍有排查价值），但同样打失败标记。
        $partial = $false
        if ($backupDir -and (Test-Path $backupDir)) {
            $files = @(Get-ChildItem -LiteralPath $backupDir -Recurse -File -ErrorAction SilentlyContinue)
            if ($files.Count -eq 0) {
                # 删空目录本身也可能被删除护栏拦下（有的机器把 Remove-Item 接管成走回收站，
                # 而 ProgramData 不在回收站覆盖范围）。删不掉不算错，但要在标记里如实写。
                try { Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction Stop } catch { }
                if (Test-Path $backupDir) { $partial = $true } else { $backupDir = $null }
            } else { $partial = $true }
        }
        $failMark = Join-Path $logDir "SNAPSHOT_FAILED_$stamp.txt"
        @(
            "at=$(Get-Date -Format 'o')"
            "reason=$($_.Exception.Message)"
            "partial=$partial"
            "dir=$(if ($backupDir) { $backupDir } else { '(空目录，已删除)' })"
            "note=此时尚未改动任何系统设置，可直接重试"
        ) | Set-Content -LiteralPath $failMark -Encoding UTF8 -ErrorAction SilentlyContinue
        Log "RESULT: SNAPSHOT_FAILED —— 快照没做完：$($_.Exception.Message)"
        Log '此时还没有改动任何系统设置，可以直接重试。'
        if ($backupDir) { Log "快照目录（不完整，仅供排查）: $backupDir" }
        else { Log '空的快照目录已删除，不留残骸。' }
        Log "失败标记: $failMark"
        exit 7
    }

    # ---------- 3. 关更新（可选，先关再破解，避免更新把 dll 换掉） ----------
    if ($DisableWindowsUpdate) {
        Log '禁用 Windows 自动更新...'
        foreach ($s in 'wuauserv','bits','usosvc','waaSMedicSvc') {
            Set-Service -Name $s -StartupType Disabled -ErrorAction SilentlyContinue
            Stop-Service -Name $s -Force -ErrorAction SilentlyContinue
        }
        New-Item -Path $targets.WinUpdateAU -Force | Out-Null
        New-ItemProperty -Path $targets.WinUpdateAU -Name NoAutoUpdate -Value 1 -PropertyType DWord -Force | Out-Null
        Log '自动更新已禁用'
    }

    # ---------- 4. 开远程桌面 + 防火墙 ----------
    Log '开启远程桌面并放行 3389...'
    Set-ItemProperty -Path $script:TsKey -Name fDenyTSConnections -Value 0 -Type DWord
    if (-not $fwBefore) {
        New-NetFirewallRule -DisplayName 'RDP-3389-TCP' -Direction Inbound -Protocol TCP -LocalPort 3389 -Action Allow -ErrorAction SilentlyContinue | Out-Null
    }
    New-Item -Path $script:RdpPolicyKey -Force | Out-Null
    New-ItemProperty -Path $script:RdpPolicyKey -Name MaxInstanceCount -Value $MaxSessions -PropertyType DWord -Force | Out-Null
    New-ItemProperty -Path $script:RdpPolicyKey -Name fSingleSessionPerUser -Value 0 -PropertyType DWord -Force | Out-Null
    Log "多会话策略已写入（上限 $MaxSessions，禁止单会话限制）"
}

$svc = Get-Service TermService
if ($svc.Status -ne 'Running') { Start-Service TermService; Start-Sleep -Seconds 2 }
Log "TermService: $((Get-Service TermService).Status)"

# ---------- 5. 定位补丁点：离线 PDB 优先，缺失才联网 ----------
Log '定位补丁点（优先用内置 PDB，离线）...'
if (-not (Test-Path $script:RdpMultiPlanDir)) { New-Item -ItemType Directory -Path $script:RdpMultiPlanDir -Force | Out-Null }
$r = Invoke-External -FilePath $exe -Arguments @('resolve','--sym-dir',$symDir,'--out',$planPath,'--offline')
if ($r.ExitCode -ne 0 -or -not (Test-Path $planPath)) {
    Log ("离线定位失败（exit={0}），尝试联网下载匹配 PDB..." -f $r.ExitCode)
    $r = Invoke-External -FilePath $exe -Arguments @('resolve','--sym-dir',$symDir,'--out',$planPath)
}
if ($r.ExitCode -ne 0 -or -not (Test-Path $planPath)) {
    Log ("RESULT: NEED_PDB —— 定位失败（退出码 {0}），该 build 无符号且联网失败，可回落 rdpwrap 兜底" -f $r.ExitCode)
    # 直接把可复制的兜底命令给出来：带上本次的账号与自备工具包路径，避免用户重复录入
    $fb = 'scripts\deploy.ps1'
    if ($BundlePath) { $fb += ' -BundlePath "' + $BundlePath + '"' }
    if ($InstallerPath) { $fb += ' -InstallerPath "' + $InstallerPath + '"' }
    if ($Username) { $fb += ' -Username ' + $Username }
    Log ("  兜底命令: " + $fb)
    Invoke-DeployReport -Dir $backupDir
    exit 4
}
Log "计划已生成: $planPath"

# ---------- 6. 注册 SYSTEM 开机任务 + 立即打补丁 ----------
if ($NoApply) {
    Log 'RESULT: PLAN_ONLY —— 仅生成计划，未应用（-NoApply）'
    Invoke-DeployReport -Dir $backupDir
    exit 0
}

Log '注册 SYSTEM 开机任务（开机自动重算偏移并重放补丁）...'
$bootArgs = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $boot
$action = New-ScheduledTaskAction -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -Argument $bootArgs
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$trigger = New-ScheduledTaskTrigger -AtStartup
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
$existing = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
if ($existing) { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false }
Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Trigger $trigger -Settings $settings -Force | Out-Null
Log "任务 $taskName 已注册（执行 $boot）"

Log '立即触发 SYSTEM 任务应用内存补丁...'
Start-ScheduledTask -TaskName $taskName
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Milliseconds 500
    $state = (Get-ScheduledTask -TaskName $taskName).State
    if ($state -ne 'Running') { break }
}
$taskInfo = Get-ScheduledTaskInfo -TaskName $taskName
Log "任务状态: $($taskInfo.LastTaskResult)（0=成功）"

# ---------- 7. 校验：补丁通过才继续建账号 ----------
Log '校验补丁是否生效...'
$chk = Invoke-External -FilePath $exe -Arguments @('check','--plan',$planPath)
$checkRc = $chk.ExitCode
$listen = Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction SilentlyContinue
$dllNow = Get-TermsrvInfo
Log "补丁 check 退出码: $checkRc（0=可用）"
Log "3389 监听: $([bool]$listen)；termsrv.dll: 资源 $($dllNow.ResourceVersion) / 二进制 $($dllNow.BinaryVersion)"

$patchOk = ($checkRc -eq 0 -and [bool]$listen)
if (-not $patchOk) {
    if ($taskInfo.LastTaskResult -ne 0) {
        Log 'RESULT: APPLY_FAILED —— SYSTEM 任务应用失败，看 logs\rdpmulti_boot_*.log 与任务历史'
    } else {
        Log 'RESULT: CHECK —— 补丁或监听未就绪，先跑 rdp_status.ps1 复核'
    }
    Log '补丁未通过校验，本轮不建账号（避免建了用户却连不上）'
    if ($backupDir) { Log "快照目录: $backupDir（回滚: restore.ps1 -Force）" }
    Log "日志: $log"
    Invoke-DeployReport -Dir $backupDir
    exit 5
}
Log '补丁已生效，进入建账号步骤'

# ---------- 8. 建远程账号（补丁通过之后） ----------
$accountCreated = $false
$userWasNew = $false
if (-not $Repair) {
    if (-not $Username -or -not $pwd) {
        $miss = @()
        if (-not $Username) { $miss += '用户名' }
        if (-not $pwd) { $miss += '密码' }
        Log ("RESULT: NEED_ACCOUNT —— 补丁已生效，但缺少{0}；现在向用户收集后执行 maintain.ps1 -Action add-user -Username <名>（密码走 `$env:RDP_PASSWORD）" -f ($miss -join '和'))
        if ($backupDir) { Log "快照目录: $backupDir（回滚: restore.ps1 -Force）" }
        Log "日志: $log"
        Invoke-DeployReport -Dir $backupDir
        exit 6
    }

    Log "建远程账号 $Username ..."
    $secPwd = ConvertTo-SecureString $pwd -AsPlainText -Force
    $userWasNew = -not [bool](Get-LocalUser -Name $Username -ErrorAction SilentlyContinue)
    if ($userWasNew) {
        New-LocalUser -Name $Username -Password $secPwd -PasswordNeverExpires:$true -AccountNeverExpires | Out-Null
        Log "用户 $Username 已创建（密码永不过期）"
    } else {
        Set-LocalUser -Name $Username -Password $secPwd -PasswordNeverExpires:$true
        Log "账号 $Username 已存在，密码已重置为本次提供的值"
    }
    $inGroup = @(Get-LocalGroupMember -Group 'Remote Desktop Users' -ErrorAction SilentlyContinue |
                 Where-Object { $_.Name -match "\\$([regex]::Escape($Username))$" })
    if ($inGroup.Count -eq 0) {
        Add-LocalGroupMember -Group 'Remote Desktop Users' -Member $Username -ErrorAction SilentlyContinue
        Log "用户 $Username 已加入远程桌面用户组"
    } else { Log "用户 $Username 已在远程桌面用户组" }
    if (Set-LocalAccountHidden -Name $Username) {
        Log "账号 $Username 已从登录界面隐藏（远程连接时手输用户名即可，本地登录界面不再显示）"
    } else {
        Log "警告：未能把 $Username 从登录界面隐藏（SpecialAccounts 写入失败），不影响远程连接" 'WARN'
    }
    $accountCreated = [bool](Get-LocalUser -Name $Username -ErrorAction SilentlyContinue)

    if ($backupDir) {
        $mp = Join-Path $backupDir 'manifest.json'
        try {
            $mf = Get-Content $mp -Raw -Encoding UTF8 | ConvertFrom-Json
            $mf.Username = $Username
            $mf.UserCreatedByDeploy = $userWasNew
            $mf.AccountStage = $(if ($accountCreated) { 'done' } else { 'failed' })
            Write-Utf8NoBom -Path $mp -Content ($mf | ConvertTo-Json -Depth 10)
        } catch { Log "manifest 更新失败：$($_.Exception.Message)" }
    }
}

# ---------- 9. 结果 ----------
Log '===== 部署结果 ====='
Log "远程桌面开关   : $((Get-ItemProperty $script:TsKey).fDenyTSConnections -eq 0)"
Log "TermService    : $((Get-Service TermService).Status)"
Log "3389 监听      : $([bool]$listen)"
Log "补丁 check     : 退出码 $checkRc（0=可用）"
Log "termsrv.dll    : 资源 $($dllNow.ResourceVersion) / 二进制 $($dllNow.BinaryVersion)"
if ($Username) { Log "远程账号       : $Username（已在远程桌面用户组: $accountCreated）" }
if ($Repair) {
    Log 'RESULT: PASS —— 补丁已重放（维护模式，未改账号）'
} elseif ($accountCreated) {
    Log 'RESULT: PASS —— 补丁生效且账号就绪'
} else {
    Log 'RESULT: PARTIAL —— 补丁已生效，账号未建成，看上面失败项'
}
if ($backupDir) { Log "快照目录: $backupDir  （回滚: powershell -File restore.ps1 -Force）" }
Log "日志: $log"

# ---------- 9.5 使用者视角 ----------
# 上面那些是给排查用的状态码，但装完之后用户真正要知道的是三件事：
# 现在能干什么、怎么连、怎么退。这一段不带时间戳，也不出现任何状态码。
function Say([string]$m) {
    Write-Host $m
    Add-Content -LiteralPath $log -Value $m -Encoding UTF8
}
if ($Repair) {
    if ($checkRc -eq 0) {
        Say ''
        Say '===== 补丁已重放 ====='
        Say '原来能连的现在还能连，账号和配置都没动。'
        Show-FeedbackHint -Brief
    }
} elseif ($accountCreated) {
    $lan = @(Get-PrimaryLanIPv4 -All)
    Say ''
    Say '===== 装好了，现在可以用了 ====='
    Say ''
    Say '从另一台设备连进来（两台要在同一个局域网，也就是同一个路由器 / WiFi 下）：'
    Say '  1) 按 Win + R，输入 mstsc，回车'
    if ($lan.Count -gt 0) {
        Say ("  2) 地址填：{0}" -f $lan[0].IP)
        if ($lan.Count -gt 1) {
            Say ("     （这台机器有 {0} 个局域网地址：{1}；哪条能通就用哪条）" -f `
                $lan.Count, (($lan | ForEach-Object { "$($_.IP) / $($_.Adapter)" }) -join '，'))
        }
    } else {
        Say '  2) 地址填：本机的局域网 IP（这次没取到，用 ipconfig 看一下 IPv4 地址）'
    }
    Say ("  3) 账号填：{0}" -f $Username)
    Say '  4) 密码就是你刚才提供的那一个。忘了可以让我重置，不用重装。'
    Say ''
    Say '连上去是一个独立的桌面：这台电脑上正在跑的程序和窗口不受影响，'
    Say '两边的鼠标键盘也不会互相抢占。一个人同时用两个桌面也可以。'
    Say ''
    Say '这台电脑重启之后会自动恢复，不需要再操作一次。'
    Say '不想用了就说一句"撤了"，或者自己跑：powershell -File scripts\uninstall.ps1 -Force'
    Say ''
    Say '嫌每次输地址麻烦的话，说一句"配连接"，我给你生成桌面图标（双击就进），'
    Say '密码也会存好，不用每次输。'
    Show-FeedbackHint
}

Log ''
Log '生成变更报告（改了什么 / 后果 / 未成功项）...'
Invoke-DeployReport -Dir $backupDir
