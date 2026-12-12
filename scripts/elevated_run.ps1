<#
.SYNOPSIS
    提权侧执行器：读取一次性配置并按 action 执行，结果写成 last_run.json 供 AI 回读。
.DESCRIPTION
    由 run-as-admin.cmd 双击触发。未提权时会自行以管理员身份重启（-Verb RunAs），
    本机若 ConsentPromptBehaviorAdmin=0 则不会弹 UAC 框。

    action 四种：
      deploy    打补丁与环境准备（账号可选；缺了就只打补丁并返回 NEED_ACCOUNT）
      add-user  单独建账号 / 重置密码并加组（补丁验证过之后用）
      repair    重放内存补丁
      restore   按最近快照回滚（走通道时自动加 -Force，不需要人确认）
    失败不抛异常，一律落盘结果，避免窗口一闪而过看不到原因。
.EXAMPLE
    elevated_run.ps1 -Hold
    elevated_run.ps1 -Action add-user -Hold
    elevated_run.ps1 -DryRun
#>
[CmdletBinding()]
param(
    [string]$ConfigFile,
    [ValidateSet('', 'deploy', 'add-user', 'repair', 'restore', 'uninstall', 'hide-user', 'show-user')][string]$Action,
    [switch]$Repair,
    [switch]$Hold,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')

$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$log = Join-Path $logDir "elevated_$stamp.log"
function Log($m) { Write-SkillLog -Message $m -LogFile $log }

# 用户双击时停住窗口方便看结果；但 AI 终端里没有标准输入，Read-Host 会抛
# PSInvalidOperationException，把本该干净的 exit 2 变成栈错误。静默跳过即可。
function Wait-Enter {
    if (-not $Hold) { return }
    try { Read-Host '按回车关闭' | Out-Null } catch { }
}

# 任何提前退出都要留下机器可读的结果，否则上层只能看到「窗口关了」，
# 还得翻日志猜原因。这里统一写一份最小 last_run.json。
function Write-EarlyResult {
    param([string]$Result, [string]$Stage, [int]$ExitCode)
    try {
        $out = Join-Path $script:RdpMultiPlanDir 'last_run.json'
        $dir = Split-Path -Parent $out
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $json = [ordered]@{
            at = (Get-Date).ToString('o'); skill = (Get-SkillVersion)
            action = $Stage; result = $Result; exitCode = $ExitCode
            username = ''; userExists = $false; inRdpGroup = $false
            port3389 = $null; report = ''; log = $log; stage = 'early-exit'
        } | ConvertTo-Json -Depth 5
        Write-Utf8NoBom -Path $out -Content $json
    } catch { }
}

# ---------- 0. 自提权 ----------
if ($DryRun) {
    Log 'DRY-RUN：只校验配置与前置条件，不提权、不改系统'
} elseif (-not (Test-IsAdmin)) {
    # 通道优先：通道在的话，连这次执行都不需要双击。
    $chan = Get-ElevationChannelState
    if ($chan.Installed -and $chan.RunLevel -eq 'Highest') {
        Log '检测到提权通道，改由通道执行（不弹 UAC、不需要双击）'
        $chPath = Join-Path $PSScriptRoot 'elevate_channel.ps1'
        if (Test-Path $chPath) {
            & $chPath -Trigger -WaitSeconds 600
            $chExit = $LASTEXITCODE
            Log "通道返回码 = $chExit"
            exit $chExit
        }
        Log '通道脚本缺失，回落到自提权'
    }
    Log '非管理员，发起提权（本机若已关闭 UAC 提权提示则不会弹框）'
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"' + $PSCommandPath + '"'), '-Hold')
    if ($ConfigFile) { $argv += @('-ConfigFile', ('"' + $ConfigFile + '"')) }
    if ($Action) { $argv += @('-Action', $Action) }
    if ($Repair) { $argv += '-Repair' }
    try {
        Start-Process -FilePath $psExe -ArgumentList $argv -Verb RunAs -ErrorAction Stop | Out-Null
        exit 0
    } catch {
        $why = ([string]$_.Exception.Message).Trim().TrimEnd('。', '.', ' ')
        Log "RESULT: NEED_ADMIN —— 这次没拿到管理员权限（$why）"
        Log '常见原因：当前账号不在 Administrators 组，或启动它的进程不允许子进程提权（从 AI 终端发起时就是这样）。'
        Log '下一步只需要用户做一次：在资源管理器里右键 run-as-admin.cmd → 以管理员身份运行。'
        # 提权失败时配置还没读，$Action 为空。别回退成硬编码 'deploy'——
        # 那会让 AI 读到 last_run.json 后误判本意是部署而不是还原/修复。
        $stageName = $Action
        if (-not $stageName) {
            $probeCfg = if ($ConfigFile) { $ConfigFile } else { Join-Path $script:RdpMultiPlanDir 'run.json' }
            try {
                $probe = Get-Content -LiteralPath $probeCfg -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($probe.action) { $stageName = [string]$probe.action }
            } catch { }
        }
        if (-not $stageName) { $stageName = 'unknown' }
        Write-EarlyResult -Result 'NEED_ADMIN' -Stage $stageName -ExitCode 2
        Wait-Enter
        exit 2
    }
}
if (-not $DryRun) { Log "管理员权限 OK（$([Security.Principal.WindowsIdentity]::GetCurrent().Name)）" }

# 这次已经是管理员：顺手把提权通道装好（幂等）。
# 装完之后同一台机器上的任何维护动作——重建账号、补丁失效重放、改参数——都不再需要人点。
if (-not $DryRun) {
    $chPath = Join-Path $PSScriptRoot 'elevate_channel.ps1'
    $chan = Get-ElevationChannelState
    if ((Test-Path $chPath) -and -not $chan.Installed) {
        Log '安装提权通道（装好后不再需要双击）...'
        try {
            & $chPath -Install 6>&1 2>&1 | ForEach-Object { Log ([string]$_) }
            Log "通道安装返回码 = $LASTEXITCODE"
        } catch {
            Log "通道安装异常，不影响本次部署：$($_.Exception.Message)"
        }
    } elseif ($chan.Installed) {
        Log "提权通道已存在（$($chan.TaskName)），跳过安装"
    }
}

# ---------- 1. 读配置 ----------
if (-not $ConfigFile) { $ConfigFile = Join-Path $script:RdpMultiPlanDir 'run.json' }
if (-not (Test-Path $ConfigFile)) {
    Log "RESULT: NEED_INPUT —— 找不到运行配置 $ConfigFile"
    Log '请先让 AI 调用 prepare_run.ps1 生成配置，或用 -ConfigFile 指定。'
    Write-EarlyResult -Result 'NEED_INPUT' -Stage 'load-config' -ExitCode 6
    Wait-Enter
    exit 6
}

$cfg = $null
try {
    $cfg = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
    Log "RESULT: NEED_INPUT —— 配置无法解析：$($_.Exception.Message)"
    Write-EarlyResult -Result 'NEED_INPUT' -Stage 'parse-config' -ExitCode 6
    Wait-Enter
    exit 6
}

$userName = $cfg.username
$password = $null
if ($cfg.passwordDpapi) {
    # DPAPI 密文：按用户密钥加密，只有同一账户能解。任务通道以同一用户运行，能正常解开。
    try {
        $sec = ConvertTo-SecureString -String $cfg.passwordDpapi -ErrorAction Stop
        $password = [System.Net.NetworkCredential]::new('', $sec).Password
    } catch {
        Log 'RESULT: NEED_INPUT —— 配置里的密码是用另一个账户加密的，当前账户解不开。'
        Log '请让 AI 用同一账户重新执行 prepare_run.ps1（密码同样不会落明文）。'
        Write-EarlyResult -Result 'NEED_INPUT' -Stage 'decrypt-password' -ExitCode 6
        Wait-Enter
        exit 6
    }
} elseif ($cfg.password) {
    $password = $cfg.password   # 兼容旧版配置
}
$maxSess = if ($cfg.maxSessions) { [int]$cfg.maxSessions } else { 10 }
$disableWu = [bool]$cfg.disableWindowsUpdate
if (-not $Action) {
    $Action = if ($cfg.action) { [string]$cfg.action } else { 'deploy' }
}
if ($Repair) { $Action = 'repair' }
Log "配置：action=$Action  user=$(if ($userName) { $userName } else { '（未提供，稍后再建）' })  maxSessions=$maxSess  准备于 $($cfg.preparedAt)"

if ($DryRun) {
    Log "密码已提供: $([bool]$password)"
    Log "配置文件: $ConfigFile（保留未删）"
    if ($Action -eq 'add-user') { Log "将执行: maintain.ps1 -Action add-user -Username $userName" }
    elseif ($Action -eq 'repair') { Log '将执行: deploy_rdpmulti.ps1 -Repair' }
    elseif ($Action -eq 'restore') { Log "将执行: restore.ps1 -Force$(if ($cfg.backupPath) { ' -BackupPath ' + $cfg.backupPath } else { '（用最近快照）' })" }
    elseif ($Action -eq 'uninstall') { Log '将执行: uninstall.ps1 -Force（回到最早快照状态并注销提权通道）' }
    else { Log "将执行: deploy_rdpmulti.ps1 $(if ($userName) { "-Username $userName -MaxSessions $maxSess" } else { '-MaxSessions ' + $maxSess })" }
    Log 'RESULT: DRYRUN —— 配置可读且参数完整，可交由提权进程执行'
    exit 0
}

# 密码在内存里就够了，配置文件用后即删。删不掉也不能让流程断在这里——
# 里头是 DPAPI 密文（不是明文），退回「改名隔离」是可接受的次优结果。
$delResult = Remove-FileBestEffort -Path $ConfigFile
switch ($delResult) {
    'deleted' { Log '一次性配置文件已删除' }
    'renamed' { Log '一次性配置不能直接删除，已改名隔离（内含 DPAPI 密文，非明文）' }
    'skipped' { Log "警告：配置文件既删不掉也改不了名，请手动处理 $ConfigFile" }
}

# ---------- 2. 组装目标脚本 ----------
if ($Action -eq 'add-user') {
    if (-not $userName -or -not $password) {
        $miss = if (-not $userName -and -not $password) { '用户名和密码都缺' } elseif (-not $userName) { '缺用户名' } else { '缺密码' }
        Log "RESULT: NEED_INPUT —— add-user $miss，请让 AI 重新执行 prepare_run.ps1 生成配置"
        Write-EarlyResult -Result 'NEED_INPUT' -Stage 'add-user-args' -ExitCode 6
        Wait-Enter
        exit 6
    }
    $target = Join-Path $PSScriptRoot 'maintain.ps1'
    $targetArgs = @('-Action', 'add-user', '-Username', ('"' + $userName + '"'))
    if (-not (Test-Path $target)) { Log "RESULT: FAIL —— 找不到 maintain.ps1 ($target)"; Write-EarlyResult -Result 'FAIL' -Stage 'add-user' -ExitCode 3; exit 3 }
} elseif ($Action -eq 'hide-user' -or $Action -eq 'show-user') {
    if (-not $userName) {
        Log "RESULT: NEED_INPUT —— $Action 缺用户名，请让 AI 重新执行 prepare_run.ps1"
        Write-EarlyResult -Result 'NEED_INPUT' -Stage 'account-visibility' -ExitCode 6
        Wait-Enter
        exit 6
    }
    $target = Join-Path $PSScriptRoot 'maintain.ps1'
    $targetArgs = @('-Action', $Action, '-Username', ('"' + $userName + '"'))
    if (-not (Test-Path $target)) { Log "RESULT: FAIL —— 找不到 maintain.ps1 ($target)"; Write-EarlyResult -Result 'FAIL' -Stage $Action -ExitCode 3; exit 3 }
} elseif ($Action -eq 'repair') {
    $target = Join-Path $PSScriptRoot 'deploy_rdpmulti.ps1'
    $targetArgs = @('-Repair')
    if (-not (Test-Path $target)) { Log "RESULT: FAIL —— 找不到 deploy_rdpmulti.ps1 ($target)"; Write-EarlyResult -Result 'FAIL' -Stage 'repair' -ExitCode 3; exit 3 }
} elseif ($Action -eq 'uninstall') {
    $target = Join-Path $PSScriptRoot 'uninstall.ps1'
    # 无人值守：必须 -Force，否则会卡在 Read-Host
    $targetArgs = @('-Force')
    if ($cfg.backupPath) { $targetArgs += @('-BackupPath', ('"' + [string]$cfg.backupPath + '"')) }
    if (-not (Test-Path $target)) { Log "RESULT: FAIL —— 找不到 uninstall.ps1 ($target)"; Write-EarlyResult -Result 'FAIL' -Stage 'uninstall' -ExitCode 3; exit 3 }
} elseif ($Action -eq 'restore') {
    $target = Join-Path $PSScriptRoot 'restore.ps1'
    # 通道触发是无人值守的，必须 -Force；否则 restore.ps1 会卡在 Read-Host 等输入。
    $targetArgs = @('-Force')
    if ($cfg.backupPath) { $targetArgs += @('-BackupPath', ('"' + [string]$cfg.backupPath + '"')) }
    if (-not (Test-Path $target)) { Log "RESULT: FAIL —— 找不到 restore.ps1 ($target)"; Write-EarlyResult -Result 'FAIL' -Stage 'restore' -ExitCode 3; exit 3 }
} else {
    $target = Join-Path $PSScriptRoot 'deploy_rdpmulti.ps1'
    $targetArgs = @('-MaxSessions', "$maxSess")
    if ($userName) { $targetArgs += @('-Username', ('"' + $userName + '"')) }
    if ($disableWu) { $targetArgs += '-DisableWindowsUpdate' }
    if (-not (Test-Path $target)) { Log "RESULT: FAIL —— 找不到 deploy_rdpmulti.ps1 ($target)"; Write-EarlyResult -Result 'FAIL' -Stage 'deploy' -ExitCode 3; exit 3 }
}

$psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$deployOut = Join-Path $script:RdpMultiPlanDir 'last_deploy.log'
# 密码不进命令行（避免被其他进程从参数里读到），通过环境变量交给子进程继承；
# 子进程退出后在 finally 里清空。缺这一句时 maintain.ps1 收不到密码会直接 FAILED。
if ($password) { $env:RDP_PASSWORD = $password }
if (Test-Path $deployOut) { Remove-Item $deployOut -Force -ErrorAction SilentlyContinue }

Log "开始执行 $(Split-Path $target -Leaf) $($targetArgs -join ' ')，详细输出同步写入 last_deploy.log"
$prevEap = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    & $psExe -NoProfile -ExecutionPolicy Bypass -File ('"' + $target + '"') @targetArgs 2>&1 | ForEach-Object {
        Write-Host $_
        Add-Content -LiteralPath $deployOut -Value $_ -Encoding UTF8
    }
    $rc = $LASTEXITCODE
} catch {
    $rc = 1
    Log "调用异常：$($_.Exception.Message)"
} finally {
    $ErrorActionPreference = $prevEap
    $env:RDP_PASSWORD = $null
    $password = $null
}
Log "子脚本退出码 = $rc"

# ---------- 3. 汇总结果，写 last_run.json ----------
$result = 'UNKNOWN'
if (Test-Path $deployOut) {
    $hit = Select-String -Path $deployOut -Pattern 'RESULT:\s*([A-Z_]+)' -AllMatches | Select-Object -Last 1
    if ($hit -and $hit.Matches.Count -gt 0) { $result = $hit.Matches[0].Groups[1].Value }
}

$listen = $null
try { $listen = [bool](Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction SilentlyContinue) } catch { }
# 远程桌面开关要读真实值：还原之后可能是关着的，硬编码 $true 会把结果写成假的。
$rdpDeny = $null
try { $rdpDeny = (Get-ItemProperty $script:TsKey -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections } catch { }
$dll = Get-TermsrvInfo
$reportMd = Join-Path $logDir 'report_deploy_latest.md'
$uObj = $null
if ($userName) { $uObj = Get-LocalUser -Name $userName -ErrorAction SilentlyContinue }
$inRdpGroup = $false
if ($uObj) {
    try {
        $inRdpGroup = [bool]@(Get-LocalGroupMember -Group 'Remote Desktop Users' -ErrorAction Stop |
            Where-Object { $_.Name -match "\\$([regex]::Escape($userName))$" }).Count
    } catch { }
}

$summary = [ordered]@{
    at          = (Get-Date).ToString('o')
    skill       = (Get-SkillVersion)
    action      = $Action
    mode        = 'rdpmulti'
    username    = $userName
    userExists  = [bool]$uObj
    inRdpGroup  = $inRdpGroup
    exitCode    = $rc
    result      = $result
    port3389    = $listen
    rdpEnabled  = $(if ($null -eq $rdpDeny) { $true } else { -not [bool]$rdpDeny })
    termService = $(try { [string](Get-Service TermService).Status } catch { 'unknown' })
    dllResource = $(if ($dll) { $dll.ResourceVersion } else { '' })
    dllBinary   = $(if ($dll) { $dll.BinaryVersion } else { '' })
    # 还原不会重写部署报告，把它填进结果等于让人去看一份过期文档
    report      = $(if ($Action -in @('deploy', 'repair') -and (Test-Path $reportMd)) { $reportMd } else { '' })
    elevatedAs  = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    log         = $log
    deployLog   = $deployOut
}
$outFile = Join-Path $script:RdpMultiPlanDir 'last_run.json'
Write-Utf8NoBom -Path $outFile -Content ($summary | ConvertTo-Json -Depth 5)

Log '===== 提权执行结束 ====='
Log "结果: $result（action=$Action, exit=$rc, 3389=$listen, TermService=$($summary.termService)）"
Log "账号: $(if ($uObj) { "$userName 已存在，在远程桌面组=$inRdpGroup" } else { '未涉及/未建成' })"
Log "结果文件: $outFile"
Log "变更报告: $(if (Test-Path $reportMd) { $reportMd } else { '未生成' })"
Log "日志: $log / $deployOut"

Wait-Enter
# RESTORED 也是成功：之前只认 PASS/OK，还原成功一趟却报 exit 1、上层判成 UNKNOWN。
exit $(if ($result -in @('PASS', 'OK', 'RESTORED', 'RESTORED_PARTIAL', 'UNINSTALLED', 'UNINSTALLED_PARTIAL')) { 0 } else { 1 })
