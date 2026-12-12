<#
.SYNOPSIS
    自愈闭环：体检 -> 按症状自动修复 -> 复检 -> 记录经验；修不了的生成可直接提 issue 的诊断报告。
.DESCRIPTION
    按当前部署模式（rdpmulti / rdpwrap / 未部署）判定症状，不再拿 rdpwrap 的症状套 rdpmulti。
    -Check    只诊断
    -Fix      自动修复（需要管理员，非管理员会尝试 UAC）
    -Report   生成脱敏诊断报告（环境指纹 + 症状 + 最近自愈记录），用于反馈给项目维护者
.EXAMPLE
    self_heal.ps1 -Check
    self_heal.ps1 -Fix
    self_heal.ps1 -Report
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Fix,
    [switch]$Report,
    [string]$Proxy
)

$ErrorActionPreference = 'Continue'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_knowledge.ps1')

$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir "self_heal_$(Get-Date -Format yyyyMMdd_HHmmss).log"
function Log($m) { Write-SkillLog -Message $m -LogFile $log }

$exeRdpmulti = Join-Path $skillRoot 'assets\rdpmulti\rdpmulti.exe'

# 体检：返回症状对象数组。Code 对应 Fix 阶段的一个策略。
function Get-Symptoms {
    $found = New-Object System.Collections.Generic.List[object]
    $mode = Get-RdpMode

    $deny = (Get-ItemProperty $script:TsKey -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections
    if ($deny -ne 0) { $found.Add([pscustomobject]@{ Code='RDP_DISABLED'; Detail="fDenyTSConnections=$deny" }) }

    $svc = Get-Service TermService -ErrorAction SilentlyContinue
    if (-not $svc) { $found.Add([pscustomobject]@{ Code='SERVICE_MISSING'; Detail='TermService 不存在' }) }
    elseif ($svc.Status -ne 'Running') { $found.Add([pscustomobject]@{ Code='SERVICE_STOPPED'; Detail="Status=$($svc.Status)" }) }

    $listen = Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction SilentlyContinue
    if (-not $listen) { $found.Add([pscustomobject]@{ Code='PORT_NOT_LISTENING'; Detail='3389 无监听' }) }

    if ($mode -eq 'rdpmulti') {
        $st = Get-RdpMultiState
        if (-not $st.PlanExists) { $found.Add([pscustomobject]@{ Code='PLAN_MISSING'; Detail="缺少 $($script:RdpMultiPlanPath)" }) }
        elseif ($st.PlanStale) { $found.Add([pscustomobject]@{ Code='PLAN_STALE'; Detail="计划 build=$($st.PlanBuild)，当前 dll=$($st.Dll.BinaryVersion)" }) }
        if (-not $st.TaskExists) {
            # 普通用户枚举不到 SYSTEM 身份的任务（注册时安全描述符只给 Administrators/SYSTEM），
            # 「看不到」不等于「不存在」。非管理员下不判缺失——否则部署明明成功，
            # 这里也会报 TASK_MISSING、给出 UNHEALTHY，和只读体检的结论互相打架。
            if (Test-IsAdmin) {
                $found.Add([pscustomobject]@{ Code='TASK_MISSING'; Detail="开机任务 $($script:RdpMultiTaskName) 缺失" })
            } else {
                $script:TaskUnverified = $true
            }
        }
        # check 要读进程内存，非管理员下不判定，避免假阳性
        $applied = Test-RdpMultiApplied -Exe $exeRdpmulti
        if ($applied -eq $false) { $found.Add([pscustomobject]@{ Code='PATCH_NOT_APPLIED'; Detail='内存补丁未生效（TermService 重启后常见）' }) }
    } elseif ($mode -eq 'rdpwrap') {
        $svcDll = (Get-ItemProperty $script:TermSvcParamsKey -Name ServiceDll -ErrorAction SilentlyContinue).ServiceDll
        if (-not $svcDll -or $svcDll -notmatch '(?i)rdpwrap|termwrap') {
            $found.Add([pscustomobject]@{ Code='WRAPPER_NOT_ACTIVE'; Detail="ServiceDll=$svcDll" })
        }
        if (Test-Path $script:RdpWrapIni) {
            $iniText = Get-Content $script:RdpWrapIni -Raw -Encoding UTF8
            $dll = Get-TermsrvInfo
            if (-not (Test-IniSection -IniText $iniText -Version $dll.BinaryVersion -RequireOffsets)) {
                $found.Add([pscustomobject]@{ Code='INI_NO_BUILD'; Detail="ini 缺 [$($dll.BinaryVersion)] 的完整段" })
            }
        } else {
            $found.Add([pscustomobject]@{ Code='INI_MISSING'; Detail='未找到 rdpwrap.ini' })
        }
    } else {
        $found.Add([pscustomobject]@{ Code='NOT_DEPLOYED'; Detail='既无 rdpmulti 任务也无 RDP Wrapper' })
    }

    return $found.ToArray()
}

# 主路径修复：交给 SYSTEM 任务重算偏移并重放（apply 必须在 SYSTEM 下执行）
function Invoke-RdpmultiRepair {
    $boot = Join-Path $PSScriptRoot 'rdpmulti_boot.ps1'
    $deploy = Join-Path $PSScriptRoot 'deploy_rdpmulti.ps1'
    if (Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue) {
        Log '  触发 SYSTEM 任务重放补丁...'
        Start-ScheduledTask -TaskName $script:RdpMultiTaskName
        for ($i = 0; $i -lt 40; $i++) {
            Start-Sleep -Milliseconds 500
            if ((Get-ScheduledTask -TaskName $script:RdpMultiTaskName).State -ne 'Running') { break }
        }
        $ti = Get-ScheduledTaskInfo -TaskName $script:RdpMultiTaskName
        Log "  任务结果: $($ti.LastTaskResult)（0=成功）"
        return ($ti.LastTaskResult -eq 0)
    }
    # 任务都没了，重建任务与计划
    Log '  开机任务缺失，执行 deploy_rdpmulti.ps1 -Repair 重建...'
    & $deploy -Repair 2>&1 | ForEach-Object { Log "  $_" }
    return [bool](Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue)
}

# 症状修复。返回 $true 表示已处理，需要复检。
function Invoke-Fix {
    param($Symptom)
    $mode = Get-RdpMode
    switch ($Symptom.Code) {
        'RDP_DISABLED' {
            Set-ItemProperty $script:TsKey -Name fDenyTSConnections -Value 0 -Type DWord -Force
            Add-HealRecord -Problem 'RDP_DISABLED' -Action 'enable-rdp' -Result 'applied'
            return $true
        }
        'SERVICE_STOPPED' {
            Start-Service TermService -ErrorAction SilentlyContinue
            Add-HealRecord -Problem 'SERVICE_STOPPED' -Action 'start-service' -Result 'applied'
            return $true
        }
        'PORT_NOT_LISTENING' {
            if ($mode -eq 'rdpmulti') { $ok = Invoke-RdpmultiRepair }
            else {
                Stop-Service TermService -Force -ErrorAction SilentlyContinue
                Start-Service TermService -ErrorAction SilentlyContinue
                $ok = $true
            }
            Add-HealRecord -Problem 'PORT_NOT_LISTENING' -Action 'restart-or-reapply' -Result $(if ($ok) { 'applied' } else { 'failed' })
            return $true
        }
        'PATCH_NOT_APPLIED' {
            $ok = Invoke-RdpmultiRepair
            Add-HealRecord -Problem 'PATCH_NOT_APPLIED' -Action 'reapply' -Result $(if ($ok) { 'applied' } else { 'failed' })
            return $true
        }
        'PLAN_STALE' {
            $ok = Invoke-RdpmultiRepair
            Add-HealRecord -Problem 'PLAN_STALE' -Action 'resolve+reapply' -Result $(if ($ok) { 'applied' } else { 'failed' })
            return $true
        }
        'PLAN_MISSING' {
            $ok = Invoke-RdpmultiRepair
            Add-HealRecord -Problem 'PLAN_MISSING' -Action 'resolve+reapply' -Result $(if ($ok) { 'applied' } else { 'failed' })
            return $true
        }
        'TASK_MISSING' {
            $ok = Invoke-RdpmultiRepair
            Add-HealRecord -Problem 'TASK_MISSING' -Action 'redeploy-task' -Result $(if ($ok) { 'applied' } else { 'failed' })
            return $true
        }
        'INI_NO_BUILD' {
            $resolver = Join-Path $PSScriptRoot 'resolve_ini.ps1'
            if (Test-Path $resolver) { & $resolver -Proxy $Proxy 2>&1 | ForEach-Object { Log "  resolve_ini: $_" } }
            Add-HealRecord -Problem 'INI_NO_BUILD' -Action 'resolve_ini' -Result 'applied'
            return $true
        }
        'INI_MISSING' {
            Add-HealRecord -Problem 'INI_MISSING' -Action 'need_deploy' -Result 'escalated' -Detail '需先跑 deploy.ps1 安装 RDP Wrapper，或改用 deploy_rdpmulti.ps1'
            return $false
        }
        'WRAPPER_NOT_ACTIVE' {
            Add-HealRecord -Problem 'WRAPPER_NOT_ACTIVE' -Action 'need_reinstall' -Result 'escalated' -Detail 'ServiceDll 未指向 wrapper，可能被杀毒隔离，需重装或加白名单'
            return $false
        }
        default {
            Add-HealRecord -Problem $Symptom.Code -Action 'none' -Result 'escalated' -Detail $Symptom.Detail
            return $false
        }
    }
}

# 诊断报告：脱敏、可直接贴到 issue。不含用户名/密码/计算机名。
function Write-DiagnosticReport {
    param($Symptoms)
    $fp = Get-EnvFingerprint
    $codes = @($Symptoms | Select-Object -ExpandProperty Code | Sort-Object)
    $fingerprint = if ($codes.Count -gt 0) { $codes -join '|' } else { 'NONE' }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# 远程桌面 skill 诊断报告')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## 环境')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| 项 | 值 |')
    [void]$sb.AppendLine('|---|---|')
    [void]$sb.AppendLine("| skill 版本 | $($fp.SkillVersion) |")
    [void]$sb.AppendLine("| 系统 | $($fp.OS) |")
    [void]$sb.AppendLine("| 架构 | $($fp.Arch) |")
    [void]$sb.AppendLine("| PowerShell | $($fp.PowerShell) |")
    [void]$sb.AppendLine("| 部署模式 | $($fp.Mode) |")
    [void]$sb.AppendLine("| termsrv.dll 资源版本 | $($fp.DllResource) |")
    [void]$sb.AppendLine("| termsrv.dll 二进制版本 | $($fp.DllBinary) |")
    [void]$sb.AppendLine("| termsrv.dll SHA256 | $($fp.DllSha256) |")
    [void]$sb.AppendLine("| 开机任务存在 | $($fp.TaskExists) |")
    [void]$sb.AppendLine("| 计划 build | $($fp.PlanBuild) |")
    [void]$sb.AppendLine("| 计划已过期 | $($fp.PlanStale) |")
    [void]$sb.AppendLine("| 管理员运行 | $($fp.IsAdmin) |")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## 症状')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("症状指纹: ``$fingerprint``")
    [void]$sb.AppendLine('')
    if ($Symptoms.Count -eq 0) { [void]$sb.AppendLine('- 无异常') }
    foreach ($s in $Symptoms) { [void]$sb.AppendLine("- ``$($s.Code)`` — $($s.Detail)") }
    [void]$sb.AppendLine('')

    # 最近自愈记录：只带时间/问题/动作/结果，不带任何账号信息
    if (Test-Path $script:HealLog) {
        $rows = @(Get-Content $script:HealLog -Encoding UTF8 | Select-Object -Last 10)
        if ($rows.Count -gt 0) {
            [void]$sb.AppendLine('## 最近自愈记录（最多 10 条）')
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine('```json')
            foreach ($r in $rows) { [void]$sb.AppendLine($r) }
            [void]$sb.AppendLine('```')
            [void]$sb.AppendLine('')
        }
    }
    [void]$sb.AppendLine('## 复现步骤')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('1. 描述执行的操作（部署 / 加用户 / 更新后失效 / 重启后失效）')
    [void]$sb.AppendLine('2. 说明预期与实际（例如：预期两人同时在线，实际第二人被踢）')
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('> 本报告由 self_heal.ps1 -Report 生成，已剔除用户名、密码、计算机名。')

    $text = $sb.ToString()
    $out = Join-Path $logDir ("report_{0}.md" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))
    Write-Utf8NoBom -Path $out -Content $text
    Write-Host ''
    Write-Host '================ 以下内容可整段复制到 GitHub Issue ================' -ForegroundColor Cyan
    Write-Host $text
    Write-Host '================================================================' -ForegroundColor Cyan
    Write-Host "RESULT: REPORT —— 已保存 $out，把上面的内容贴到项目 issue 即可" -ForegroundColor Green
}

$script:TaskUnverified = $false
Log '===== 自愈诊断 ====='
$symptoms = @(Get-Symptoms)
if ($symptoms.Count -eq 0) {
    Log '体检正常，无症状'
    if ($script:TaskUnverified) {
        Log '（开机任务的存在性需管理员确认：普通权限看不到 SYSTEM 任务，不算异常）'
    }
    Add-HealRecord -Problem 'health' -Action 'check' -Result 'ok'
    Log 'RESULT: HEALTHY'
    exit 0
}
foreach ($s in $symptoms) { Log "症状: $($s.Code) — $($s.Detail)" }

if ($Report) {
    Write-DiagnosticReport -Symptoms $symptoms
    Write-Host ''
    Write-Host '这份报告已剔除用户名、密码、计算机名，可以直接贴进 issue：' -ForegroundColor DarkGray
    Write-Host '  https://github.com/linruowuyin/windows-rdp-skills/issues' -ForegroundColor DarkGray
    Write-Host '（旁边的 agent 也可以照着它写一条草稿，你过目后再决定发不发。）' -ForegroundColor DarkGray
    exit 0
}
if ($Check) {
    $codes = @($symptoms | Select-Object -ExpandProperty Code) -join ','
    Log "RESULT: UNHEALTHY —— 症状 $($symptoms.Count) 个: $codes（加 -Fix 修复，-Report 生成反馈报告）"
    Show-FeedbackHint -Brief
    exit 1
}
if (-not $Fix) {
    Log '（仅诊断；加 -Fix 执行自动修复，加 -Report 生成反馈报告）'
    Log 'RESULT: UNHEALTHY'
    Show-FeedbackHint -Brief
    exit 1
}

if (-not (Test-IsAdmin)) {
    Log '修复需要管理员，尝试 UAC 自提权...'
    Clear-ProxyEnvDuplicates
    $a = @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $PSCommandPath + '"'),'-Fix')
    if ($Proxy) { $a += @('-Proxy',('"' + $Proxy + '"')) }
    try {
        Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $a -Verb RunAs -ErrorAction Stop
        Log '已发起提权，请在弹窗点"是"；本进程退出。'
    } catch {
        Log "RESULT: NEED_ADMIN —— 无法自动提权（$($_.Exception.Message)）。请用管理员 PowerShell 运行。"
    }
    exit
}

# 修复循环：最多 3 轮，症状消失即停
$maxRounds = 3
for ($round = 1; $round -le $maxRounds; $round++) {
    Log "--- 修复轮次 $round ---"
    $before = @(Get-Symptoms)
    if ($before.Count -eq 0) { Log '症状已消失'; break }
    foreach ($s in $before) {
        Log "处理 $($s.Code)..."
        $handled = Invoke-Fix -Symptom $s
        if (-not $handled) { Log "  $($s.Code) 无法自动处理，需人工介入" }
    }
    Start-Sleep -Seconds 2
}

$remaining = @(Get-Symptoms)
if ($remaining.Count -eq 0) { Log 'RESULT: HEALED'; exit 0 }

$codes = @($remaining | Select-Object -ExpandProperty Code) -join ','
Log "RESULT: NEED_HUMAN —— 残留症状: $codes"
foreach ($s in $remaining) { Log "  - $($s.Code): $($s.Detail)" }
# 同一问题反复出现，说明脚本逻辑该改了，而不是反复修
foreach ($code in ($remaining | Select-Object -ExpandProperty Code -Unique)) {
    $n = Get-HealProblemCount -Problem $code -SinceDays 7
    if ($n -ge 3) { Log "  注意: $code 7 天内出现 $n 次，建议更新 skill 修复逻辑并发起 issue" }
}
Log '提示: 运行 self_heal.ps1 -Report 生成可直接提交的诊断报告'
exit 2
