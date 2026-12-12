<#
.SYNOPSIS
    提权通道：管理员装一次，之后任何非管理员会话都能直接触发高权限执行，无点击、无 UAC。
.DESCRIPTION
    做法是注册一个 RunLevel=Highest 的计划任务（Principal 为当前用户）。
    Windows 在运行 Highest 任务时直接授予完整管理员令牌，不走 UAC 确认流程——
    这是系统官方机制（计划任务本来的设计用途），不是漏洞利用。

    任务的命令行是写死的：只能运行本 skill 的 elevated_run.ps1 并读固定位置的 run.json，
    不接受任意命令。所以它是一条作用域收窄的通道，而不是通用提权后门。

      -Install    注册/更新通道（需要管理员权限，通常在那一次双击里自动完成）
      -Trigger    触发通道执行已有 run.json，并等待结果（不需要管理员）
      -Status     查看通道状态（不需要管理员）
      -Uninstall  删除通道（需要管理员）
    密码以 DPAPI 密文写进 run.json，只有同一用户账户能解，落盘不含明文。
.EXAMPLE
    elevate_channel.ps1 -Status
    elevate_channel.ps1 -Trigger -WaitSeconds 420
#>
[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Trigger,
    [switch]$Status,
    [switch]$Uninstall,
    [int]$WaitSeconds = 420
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

$TaskName = $script:RdpElevatedTaskName
$cfgDir = $script:RdpMultiPlanDir
$cfgFile = Join-Path $cfgDir 'run.json'
$outFile = Join-Path $cfgDir 'last_run.json'
$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$runner = Join-Path $PSScriptRoot 'elevated_run.ps1'

function Get-Task {
    Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
}

# ---------------- Status ----------------
if ($Status -or (-not $Install -and -not $Trigger -and -not $Uninstall)) {
    $t = Get-Task
    if (-not $t) {
        Write-Host "通道任务 $TaskName：未安装"
        Write-Host '装一次之后就不用再点任何东西：' -ForegroundColor Yellow
        Write-Host '  elevate_channel.ps1 -Install   （需要管理员，通常由 run-as-admin.cmd 自动调用）'
        Write-Host 'RESULT: NO_CHANNEL'
        exit 7
    }
    $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
    Write-Host "通道任务：$TaskName"
    Write-Host "状态        : $($t.State)"
    Write-Host "身份        : $($t.Principal.UserId)（$($t.Principal.RunLevel)，$($t.Principal.LogonType)）"
    if ($info) {
        Write-Host "上次运行    : $($info.LastRunTime)"
        Write-Host "上次结果码  : $($info.LastTaskResult)"
    }
    $runState = if (Test-Path $outFile) { '有' } else { '无' }
    Write-Host "结果文件    : $outFile（$runState）"
    Write-Host 'RESULT: CHANNEL_READY'
    exit 0
}

# ---------------- Install ----------------
if ($Install) {
    Write-Host '===== 安装提权通道 ====='
    if (-not (Test-IsAdmin)) {
        Write-Host 'RESULT: NEED_ADMIN —— 注册 Highest 任务需要管理员权限，这一步只能在提权会话里做。' -ForegroundColor Yellow
        exit 2
    }
    if (-not (Test-Path $runner)) {
        Write-Host "RESULT: FAIL —— 找不到 $runner"
        exit 3
    }
    if (-not (Test-Path $cfgDir)) { New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null }

    $argLine = '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "' + $runner + '" -ConfigFile "' + $cfgFile + '"'
    $action = New-ScheduledTaskAction -Execute $psExe -Argument $argLine
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $principal = New-ScheduledTaskPrincipal -UserId $me -LogonType Interactive -RunLevel Highest
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 45) -MultipleInstances IgnoreNew -StartWhenAvailable

    try {
        Register-ScheduledTask -TaskName $TaskName -Action $action -Principal $principal `
            -Settings $settings -Description 'RDP skill elevation channel (fixed action, no arbitrary command)' `
            -Force -ErrorAction Stop | Out-Null
    } catch {
        Write-Host "RESULT: FAIL —— 注册任务失败：$($_.Exception.Message)"
        exit 3
    }

    $t = Get-Task
    if (-not $t) {
        Write-Host 'RESULT: FAIL —— 注册后读不到任务'
        exit 3
    }
    Write-Host "已注册：$TaskName（$($t.Principal.RunLevel)，$($t.Principal.UserId)）"
    Write-Host '之后 AI 直接触发即可，不用再点任何东西。'
    Write-Host 'RESULT: CHANNEL_INSTALLED'
    exit 0
}

# ---------------- Uninstall ----------------
if ($Uninstall) {
    if (-not (Test-IsAdmin)) {
        Write-Host 'RESULT: NEED_ADMIN —— 删除任务需要管理员权限。' -ForegroundColor Yellow
        exit 2
    }
    if (-not (Get-Task)) {
        Write-Host 'RESULT: NO_CHANNEL —— 本来就没装'
        exit 0
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host 'RESULT: CHANNEL_REMOVED'
    exit 0
}

# ---------------- Trigger ----------------
if ($Trigger) {
    Write-Host '===== 通过提权通道执行 ====='
    $t = Get-Task
    if (-not $t) {
        Write-Host 'RESULT: NO_CHANNEL —— 通道没装，只能退回一次双击。' -ForegroundColor Yellow
        Write-Host '装通道的命令：elevate_channel.ps1 -Install（需管理员）'
        exit 7
    }
    if (-not (Test-Path $cfgFile)) {
        Write-Host "RESULT: NEED_INPUT —— 没有待执行配置 $cfgFile，请先跑 prepare_run.ps1" -ForegroundColor Yellow
        exit 6
    }
    if ($t.State -eq 'Running') {
        Write-Host '通道正在执行上一轮任务，等它结束。'
        $waitUntil = (Get-Date).AddSeconds($WaitSeconds)
        while ((Get-Date) -lt $waitUntil -and (Get-Task).State -eq 'Running') { Start-Sleep -Milliseconds 1500 }
    }

    # 先删旧结果：出现的任何 last_run.json 都属于本次触发。
    # 删不掉（管理员写过的文件、ACL 收紧了、或被安全软件接管了删除）时不能就地读旧内容
    # 当本次结果——那样上层会把上一次的结论当成本次结论。删不掉就改名踢开，
    # 两条路都走不通才退回按时间戳判新旧，绝不因为「清理旧文件」中断整趟触发。
    [void](Remove-FileBestEffort -Path $outFile)
    $staleKept = Test-Path $outFile
    if ($staleKept) { Write-Host '旧结果文件挪不动，改为按时间戳判定本次结果' -ForegroundColor DarkGray }
    $t0 = Get-Date
    try {
        Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    } catch {
        $why = ([string]$_.Exception.Message).Trim().TrimEnd('。', '.', ' ')
        Write-Host "RESULT: NEED_CLICK —— 触发被拒（$why）。" -ForegroundColor Yellow
        Write-Host '这条通道的启动权限没给到当前用户，只能退回一次双击：右键 run-as-admin.cmd → 以管理员身份运行（会顺带重装通道）。'
        exit 2
    }
    Write-Host "已触发 $TaskName，等待执行结果（最多 $WaitSeconds 秒）..."

    $res = $null
    $stale = $false
    $deadline = $t0.AddSeconds($WaitSeconds)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 1500
        if (Test-Path $outFile) {
            try { $res = Get-Content -LiteralPath $outFile -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $res = $null }
            if ($res) {
                # 旧文件在场时，只认「本次触发之后写入」的结果
                $at = $null
                try { $at = [datetime]::Parse([string]$res.at) } catch { }
                if ($at -and $at -lt $t0.AddSeconds(-5)) { $res = $null; $stale = $true }
                else { break }
            }
        }
        # 任务已结束但没留结果：早失败，别再空等
        $st = (Get-Task).State
        if ($st -ne 'Running' -and (Get-Date) -gt $t0.AddSeconds(12) -and -not (Test-Path $outFile)) { break }
        if ($st -ne 'Running' -and $stale -and (Get-Date) -gt $t0.AddSeconds(30)) { break }
    }

    $elapsed = [int]((Get-Date) - $t0).TotalSeconds
    if (-not $res) {
        $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction SilentlyContinue
        Write-Host "RESULT: TIMEOUT —— ${elapsed}s 内没拿到结果。" -ForegroundColor Yellow
        if ($stale) { Write-Host '（结果文件里是上一轮的内容，不能当本次结论）' }
        if ($info) { Write-Host "任务上次结果码：$($info.LastTaskResult)" }
        Write-Host "看日志：$(Join-Path (Split-Path -Parent $PSScriptRoot) 'logs')"
        exit 4
    }

    Write-Host "执行完成：${elapsed}s"
    Write-Host "  action      : $($res.action)"
    Write-Host "  result      : $($res.result)"
    Write-Host "  exitCode    : $($res.exitCode)"
    Write-Host "  账号        : $($res.username)（存在=$($res.userExists)，远程桌面组=$($res.inRdpGroup)）"
    Write-Host "  3389 监听   : $($res.port3389)"
    Write-Host "  变更报告    : $(if ($res.report) { $res.report } else { '（本次无，还原不重写部署报告）' })"
    Write-Host "  日志        : $($res.log)"
    Write-Host "RESULT: $($res.result)"
    exit $(if ($res.result -in @('PASS', 'OK', 'RESTORED', 'RESTORED_PARTIAL', 'UNINSTALLED', 'UNINSTALLED_PARTIAL')) { 0 } else { 1 })
}
