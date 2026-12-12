<#
.SYNOPSIS
    多用户远程桌面日常维护：重放补丁 / 增删隐藏用户 / 开关远程桌面 / 禁用恢复更新 / 撤补丁。
    全部可由 AI 直接执行，无需打开任何 GUI 工具。
    注意：本脚本不负责「还原」和「彻底卸载」——那是 restore.ps1 与 uninstall.ps1 的职责。
.EXAMPLE
    maintain.ps1 -Action reapply-patch
    $env:RDP_PASSWORD='P@ssw0rd'; maintain.ps1 -Action add-user -Username rdp2
    maintain.ps1 -Action hide-user -Username rdp2
    maintain.ps1 -Action remove-patch      # 只撤补丁，不动注册表/账号；彻底卸载请用 uninstall.ps1
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [ValidateSet('reapply-patch','add-user','remove-user','hide-user','show-user','reset-password','enable-rdp','disable-rdp','block-update','unblock-update','remove-patch','uninstall','import-reg','reg-get','reg-set','reg-delete','install-gpedit','sfc','fix-termsrv')]
    [string]$Action,
    [string]$RegPath,
    [string]$RegName,
    [string]$RegValue,
    [string]$RegType = 'String',
    [string]$Username,
    [string]$Password,
    [string]$Proxy,
    [switch]$AsAdmin,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')
$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir "maintain_$(Get-Date -Format yyyyMMdd_HHmmss).log"
function Log($m) { Write-SkillLog -Message $m -LogFile $log }

$isAdmin = Test-IsAdmin
# 只读动作无需提权；其余动作在非管理员下尝试 UAC，失败则明确提示退出
if (-not $isAdmin -and $Action -ne 'reg-get') {
    Clear-ProxyEnvDuplicates
    Log '非管理员，尝试 UAC 自提权...'
    $a = New-Object System.Collections.Generic.List[string]
    $a.Add('-NoProfile'); $a.Add('-ExecutionPolicy'); $a.Add('Bypass'); $a.Add('-File'); $a.Add('"' + $PSCommandPath + '"')
    foreach ($k in $PSBoundParameters.Keys) {
        $v = $PSBoundParameters[$k]
        if ($v -is [System.Management.Automation.SwitchParameter]) { if ($v) { $a.Add('-' + $k) } }
        else { $a.Add('-' + $k); $a.Add('"' + [string]$v + '"') }
    }
    try {
        Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $a -Verb RunAs -ErrorAction Stop
        Log '已发起提权，请在弹窗点"是"；本进程退出。'
    } catch {
        Log "RESULT: NEED_ADMIN —— 无法自动提权（$($_.Exception.Message)）。请用管理员 PowerShell 运行本脚本。"
    }
    exit
}

$pwd = $Password
if (-not $pwd -and $env:RDP_PASSWORD) { $pwd = $env:RDP_PASSWORD }
$code = 'OK'

try {
    switch ($Action) {
        'reapply-patch' {
            # TermService 重启后内存补丁会丢，走 SYSTEM 任务重放（apply 必须在 SYSTEM 下执行）
            if (-not (Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue)) {
                $code = 'NEED_DEPLOY'
                Log '未找到 rdpmulti 开机任务；请先运行 deploy_rdpmulti.ps1（或 -Repair）'
            } else {
                Log '触发 SYSTEM 任务重算偏移并重放补丁...'
                Start-ScheduledTask -TaskName $script:RdpMultiTaskName
                for ($i = 0; $i -lt 40; $i++) {
                    Start-Sleep -Milliseconds 500
                    if ((Get-ScheduledTask -TaskName $script:RdpMultiTaskName).State -ne 'Running') { break }
                }
                $ti = Get-ScheduledTaskInfo -TaskName $script:RdpMultiTaskName
                Log "任务结果: $($ti.LastTaskResult)（0=成功）"
                if ($ti.LastTaskResult -ne 0) { $code = 'FAILED' }
            }
        }
        'add-user' {
            if (-not $Username -or -not $pwd) { throw 'add-user 需要 -Username 和密码（-Password 或 $env:RDP_PASSWORD）' }
            $sec = ConvertTo-SecureString $pwd -AsPlainText -Force
            if (Get-LocalUser -Name $Username -ErrorAction SilentlyContinue) {
                Set-LocalUser -Name $Username -Password $sec -PasswordNeverExpires:$true
                Log "用户已存在，密码已重置为本次提供的值"
            } else {
                New-LocalUser -Name $Username -Password $sec -PasswordNeverExpires:$true -AccountNeverExpires | Out-Null
                Log "用户 $Username 已创建"
            }
            Add-LocalGroupMember -Group 'Remote Desktop Users' -Member $Username -ErrorAction SilentlyContinue
            Log '已加入远程桌面用户组'
            # 远程专用账号不需要本地登录，默认从欢迎屏幕隐藏
            if (Set-LocalAccountHidden -Name $Username) { Log "$Username 已从登录界面隐藏（远程连接不受影响）" }
            else { Log '警告：未能从登录界面隐藏，不影响远程连接' }
            if ($AsAdmin) {
                Add-LocalGroupMember -Group 'Administrators' -Member $Username -ErrorAction SilentlyContinue
                Log '已按 -AsAdmin 加入管理员组（该账号可完全控制系统）'
            }
        }
        'remove-user' {
            if (-not $Username) { throw 'remove-user 需要 -Username' }
            if (-not $Force) { throw '删除用户不可逆，需显式传 -Force 确认（AI 调用前应先向用户确认）' }
            Log "删除用户 $Username（已 -Force 确认）"
            Remove-LocalUser -Name $Username -ErrorAction Stop
            # 账号没了，SpecialAccounts 里的条目就是孤儿，顺手清掉
            [void](Set-LocalAccountHidden -Name $Username -Unhide)
            Log '用户已删除（登录界面隐藏项已清理）'
        }
        'hide-user' {
            if (-not $Username) { throw 'hide-user 需要 -Username' }
            if (-not (Set-LocalAccountHidden -Name $Username)) { throw '写入 SpecialAccounts 失败' }
            Log "用户 $Username 已隐藏（登录界面不显示，账号仍可远程登录）"
        }
        'show-user' {
            if (-not $Username) { throw 'show-user 需要 -Username' }
            if (-not (Set-LocalAccountHidden -Name $Username -Unhide)) { throw '清除 SpecialAccounts 失败' }
            Log "用户 $Username 已取消隐藏"
        }
        'reset-password' {
            if (-not $Username -or -not $pwd) { throw 'reset-password 需要 -Username 和密码（-Password 或 $env:RDP_PASSWORD）' }
            $sec = ConvertTo-SecureString $pwd -AsPlainText -Force
            Set-LocalUser -Name $Username -Password $sec -PasswordNeverExpires:$true -ErrorAction Stop
            Log "用户 $Username 密码已重置且永不过期"
        }
        'enable-rdp' {
            Set-ItemProperty $script:TsKey -Name fDenyTSConnections -Value 0 -Type DWord
            Enable-NetFirewallRule -DisplayGroup '远程桌面' -ErrorAction SilentlyContinue
            Start-Service TermService -ErrorAction SilentlyContinue
            Log '远程桌面已开启'
            # TermService 重启会清掉内存补丁，主路径下顺手重放一次
            if ((Get-RdpMode) -eq 'rdpmulti' -and (Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue)) {
                Log '检测到 rdpmulti 部署，重放内存补丁...'
                Start-ScheduledTask -TaskName $script:RdpMultiTaskName
            }
        }
        'disable-rdp' {
            Set-ItemProperty $script:TsKey -Name fDenyTSConnections -Value 1 -Type DWord
            Stop-Service TermService -Force -ErrorAction SilentlyContinue
            Log '远程桌面已关闭（重新开启后请执行 reapply-patch 恢复多会话）'
        }
        'block-update' {
            Log '禁用 Windows 自动更新...'
            foreach ($s in 'wuauserv','bits','usosvc','waaSMedicSvc') {
                $svc = Get-Service -Name $s -ErrorAction SilentlyContinue
                if ($svc) {
                    try { Stop-Service -Name $s -Force -ErrorAction SilentlyContinue } catch { }
                    try { Set-Service -Name $s -StartupType Disabled -ErrorAction SilentlyContinue } catch { }
                }
            }
            $au = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
            New-Item $au -Force | Out-Null
            New-ItemProperty $au -Name NoAutoUpdate -Value 1 -PropertyType DWord -Force | Out-Null
            Log '已禁用（服务 Disabled + 策略 NoAutoUpdate=1）'
        }
        'unblock-update' {
            Log '恢复 Windows 自动更新...'
            foreach ($s in 'wuauserv','bits','usosvc','waaSMedicSvc') {
                $svc = Get-Service -Name $s -ErrorAction SilentlyContinue
                if ($svc) { try { Set-Service -Name $s -StartupType Manual -ErrorAction SilentlyContinue } catch { } }
            }
            $au = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
            Remove-ItemProperty $au -Name NoAutoUpdate -ErrorAction SilentlyContinue
            Log '已恢复（服务设为手动，系统按需启动）'
        }
        'uninstall' {
            # 这里不做「卸载」。这个分支只撤补丁+卸 rdpwrap，
            # 不还原注册表/账号/防火墙，和 uninstall.ps1 同名不同义，被选错的概率很高。
            Log '本脚本不再提供卸载动作：它只撤补丁，不还原注册表、策略和账号。'
            Log '  彻底卸载（回到最早一次部署前）: scripts\uninstall.ps1 -Force'
            Log '  或走提权通道零点击           : scripts\prepare_run.ps1 -Action uninstall'
            Log '  仅撤掉内存补丁               : maintain.ps1 -Action remove-patch'
            Log 'RESULT: FAILED —— uninstall 已迁至 uninstall.ps1，本脚本不再执行此动作'
            exit 2
        }
        'remove-patch' {
            $did = @()
            if (Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue) {
                Log "注销 rdpmulti 开机任务 $($script:RdpMultiTaskName)..."
                Unregister-ScheduledTask -TaskName $script:RdpMultiTaskName -Confirm:$false
                Stop-Service TermService -Force -ErrorAction SilentlyContinue
                Start-Service TermService -ErrorAction SilentlyContinue
                $did += 'rdpmulti'
                Log '内存补丁已随 TermService 重启清除'
            }
            if (Test-Path 'C:\Program Files\RDP Wrapper') {
                Log '卸载 RDP Wrapper...'
                $inst = 'C:\Program Files\RDP Wrapper\RDPWInst.exe'
                if (Test-Path $inst) { & $inst -u 2>&1 | ForEach-Object { Log $_ } }
                else { Log '未找到 RDPWInst.exe，删除目录' ; Remove-Item 'C:\Program Files\RDP Wrapper' -Recurse -Force -ErrorAction SilentlyContinue }
                $did += 'rdpwrap'
            }
            if ($did.Count -eq 0) { Log '两种方案都未安装，无需撤补丁' }
            else { Log ("已撤掉: " + ($did -join ' + ')) }
            Log '提示: 远程桌面开关/多会话策略/防火墙规则/账号未动，需要还原或彻底卸载请用 restore.ps1 / uninstall.ps1'
        }
        'import-reg' {
            # 本机 reg.exe 被禁用，且 skill 已用 fix-termsrv 覆盖备用注册表功能。
            # 这里保留入口：预览 .reg 内容并引导用 reg-set 逐项写入。
            if (-not $RegPath) { throw 'import-reg 需要 -RegPath 指向 .reg 文件' }
            if (-not (Test-Path $RegPath)) { throw "找不到 reg 文件: $RegPath" }
            Log 'reg.exe 被本机安全策略禁用，改为解析 .reg 预览：'
            Get-Content $RegPath | Where-Object { $_ -match '^\[' -or $_ -match '=' } | ForEach-Object { Log "  $_" }
            Log '如需应用，请用 maintain.ps1 -Action reg-set/reg-delete 逐项写入；或直接用 fix-termsrv 修复 TermService。'
        }
        'reg-get' {
            if (-not $RegPath) { throw 'reg-get 需要 -RegPath 注册表路径' }
            if ($RegName) {
                $v = (Get-ItemProperty -Path $RegPath -Name $RegName -ErrorAction SilentlyContinue).$RegName
                Log ("{0}\{1} = {2}" -f $RegPath, $RegName, $v)
            } else {
                Get-ItemProperty -Path $RegPath -ErrorAction SilentlyContinue | Format-List | Out-String | ForEach-Object { Log $_ }
            }
        }
        'reg-set' {
            if (-not $RegPath -or -not $RegName) { throw 'reg-set 需要 -RegPath 和 -RegName' }
            New-Item -Path $RegPath -Force | Out-Null
            New-ItemProperty -Path $RegPath -Name $RegName -Value $RegValue -PropertyType $RegType -Force | Out-Null
            Log ("已设置 {0}\{1} = {2} ({3})" -f $RegPath, $RegName, $RegValue, $RegType)
        }
        'reg-delete' {
            if (-not $RegPath) { throw 'reg-delete 需要 -RegPath' }
            if ($RegName) { Remove-ItemProperty -Path $RegPath -Name $RegName -ErrorAction SilentlyContinue; Log "已删除值 $RegPath\$RegName" }
            else { Remove-Item -Path $RegPath -Recurse -Force -ErrorAction SilentlyContinue; Log "已删除键 $RegPath" }
        }
        'install-gpedit' {
            Log '家庭版安装组策略客户端（原 bat 功能3的 cmdlet 实现）...'
            $pkgs = @(Get-ChildItem 'C:\Windows\servicing\Packages' -Filter 'Microsoft-Windows-GroupPolicy-ClientExtensions-Package~3*.mum' -ErrorAction SilentlyContinue)
            $pkgs += @(Get-ChildItem 'C:\Windows\servicing\Packages' -Filter 'Microsoft-Windows-GroupPolicy-ClientTools-Package~3*.mum' -ErrorAction SilentlyContinue)
            if ($pkgs.Count -eq 0) {
                Log '未找到组策略安装包，或系统已内置'
            } else {
                foreach ($p in $pkgs) {
                    try { dism /Online /NoRestart /Add-Package:"$($p.FullName)" 2>&1 | ForEach-Object { Log $_ } }
                    catch { Log "安装失败 $($p.Name): $($_.Exception.Message)" }
                }
                Log '完成。打开 gpedit.msc 验证；无需重启。'
            }
        }
        'sfc' {
            Log '运行系统文件检查 sfc /scannow（耗时较久，修复"内部错误"）...'
            try { sfc /scannow 2>&1 | ForEach-Object { Log $_ } }
            catch { Log "sfc 执行失败: $($_.Exception.Message)" }
            Log 'sfc 结束。建议随后运行 rdp_status.ps1 与 resolve_ini.ps1 复核。'
        }
        'fix-termsrv' {
            Log '修复 TermService 注册表结构（原备用 .reg 文件的 cmdlet 等效）...'
            $tp = 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService'
            $par = "$tp\Parameters"
            New-Item $par -Force | Out-Null
            Set-ItemProperty $tp -Name 'DependOnService' -Value @('RPCSS') -Type MultiString -Force
            Set-ItemProperty $tp -Name 'Start' -Value 3 -Type DWord -Force
            $dll = Get-ChildItem 'C:\Program Files\RDP Wrapper' -Filter 'rdpwrap.dll' -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($dll) { Set-ItemProperty $par -Name 'ServiceDll' -Value $dll.FullName -Type ExpandString -Force; Log "ServiceDll 已指向 $($dll.FullName)" }
            else { Log '未找到 rdpwrap.dll；ServiceDll 保持原值（本机若是 rdpmulti 路径，这本来就是对的）' }
            Log 'TermService 结构已修复，建议重启服务或运行 resolve_ini.ps1'
        }
    }
} catch {
    $code = 'FAILED'
    Log "ERROR: $($_.Exception.Message)"
}

Log "RESULT: $code -Action $Action"
Log "日志: $log"
if ($code -eq 'FAILED') { exit 1 }
if ($code -eq 'NEED_DEPLOY') { exit 5 }
