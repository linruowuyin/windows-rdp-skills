<#
.SYNOPSIS
    为非管理员会话准备一次性运行配置，供用户双击 run-as-admin.cmd 完成提权执行。
.DESCRIPTION
    配置里带一个 action，决定提权窗口做什么：
      deploy    打补丁 + 环境准备 + 建账号（默认要账号密码，-NoAccount 可只打补丁）
      add-user  单独建账号/重置密码（补丁已验证过之后再用）
      repair    补丁丢了/系统更新后重放
      restore   按最近快照回滚（不需要账号密码）
    一次问全账号，只让用户双击一次：deploy 内部仍按「先校验补丁、通过后才建号」执行。
    密码优先从 $env:RDP_PASSWORD 取，不进命令行。
.EXAMPLE
    $env:RDP_PASSWORD='..'; prepare_run.ps1 -Username rdpuser      # 推荐：一次建号
    prepare_run.ps1 -NoAccount                                     # 只打补丁，暂不建号
    $env:RDP_PASSWORD='..'; prepare_run.ps1 -Action add-user -Username rdpuser
    $env:RDP_PASSWORD='..'; prepare_run.ps1 -Action repair
    prepare_run.ps1 -Action restore                                # 回滚到最近快照，不需要账号
#>
[CmdletBinding()]
param(
    [string]$Username,
    [string]$Password,
    [int]$MaxSessions = 10,
    [ValidateSet('deploy', 'add-user', 'repair', 'restore', 'uninstall', 'hide-user', 'show-user')][string]$Action = 'deploy',
    [string]$BackupPath,
    [switch]$Repair,
    [switch]$NoAccount,
    [switch]$DisableWindowsUpdate,
    [switch]$PrepareOnly,
    [int]$WaitSeconds = 420
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

Write-Host '===== 准备提权运行配置 ====='
if ($Repair) { $Action = 'repair' }

if (Test-IsAdmin) {
    Write-Host '当前已是管理员权限，无需准备配置，直接执行：' -ForegroundColor Green
    switch ($Action) {
        'add-user' { Write-Host "  $PSScriptRoot\maintain.ps1 -Action add-user -Username <名>" }
        'hide-user' { Write-Host "  $PSScriptRoot\maintain.ps1 -Action hide-user -Username <名>" }
        'show-user' { Write-Host "  $PSScriptRoot\maintain.ps1 -Action show-user -Username <名>" }
        'repair'   { Write-Host "  $PSScriptRoot\deploy_rdpmulti.ps1 -Repair" }
        'restore'  { Write-Host "  $PSScriptRoot\restore.ps1 -Force" }
        default    { Write-Host "  $PSScriptRoot\deploy_rdpmulti.ps1 -Username <名>" }
    }
    Write-Host "RESULT: DIRECT —— 已是管理员，直接运行（action=$Action）"
    exit 0
}

$pwd = $Password
if (-not $pwd -and $env:RDP_PASSWORD) {
    $pwd = $env:RDP_PASSWORD
    Write-Host '密码取自环境变量 RDP_PASSWORD（未进入命令行参数）'
}

# 账号策略：一次问全，只让用户双击一次。
#   deploy  默认必须带账号——补丁校验通过后自动建号（脚本内部顺序不变：先校验、后建号）
#   add-user 必须带账号
#   -NoAccount 是显式逃生口：确实只想先打补丁、账号以后再说
$needAccount = ($Action -eq 'add-user') -or ($Action -eq 'deploy' -and -not $NoAccount)
if ($Action -in @('restore','uninstall')) { $needAccount = $false }   # 回滚/卸载不碰账号密码
if ($Action -in @('hide-user','show-user')) {
    # 登录界面可见性只改注册表，只要用户名
    if (-not $Username) {
        Write-Host 'RESULT: NEED_INPUT —— 需要 -Username 指定要处理哪个账号' -ForegroundColor Yellow
        exit 6
    }
    $needAccount = $false
}
if ($needAccount) {
    if (-not $Username) {
        Write-Host 'RESULT: NEED_INPUT —— 还没拿到用户名，不能生成配置。' -ForegroundColor Yellow
        Write-Host 'deploy 会一并建号，请先向用户要「用户名 + 密码」，然后执行：'
        Write-Host '  $env:RDP_PASSWORD=''<密码>''; prepare_run.ps1 -Username <名字>'
        Write-Host '如果用户明确只想先打补丁、暂不建号，加 -NoAccount（之后还需单独一次 add-user 提权）。'
        exit 6
    }
    if (-not $pwd) {
        Write-Host 'RESULT: NEED_INPUT —— 有用户名但缺密码：请设置 $env:RDP_PASSWORD（或 -Password）。' -ForegroundColor Yellow
        Write-Host '密码只进配置文件与本进程内存，不进命令行参数；配置文件用后即删。'
        exit 6
    }
}

$cfgDir = $script:RdpMultiPlanDir
if (-not (Test-Path $cfgDir)) { New-Item -ItemType Directory -Path $cfgDir -Force | Out-Null }
$cfg = Join-Path $cfgDir 'run.json'

$payload = [ordered]@{
    preparedAt           = (Get-Date).ToString('o')
    preparedBy           = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    skill                = (Get-SkillVersion)
    action               = $Action
    username             = $Username
    maxSessions          = $MaxSessions
    disableWindowsUpdate = [bool]$DisableWindowsUpdate
}
if ($BackupPath) { $payload['backupPath'] = $BackupPath }
# 密码不落明文：用 DPAPI 按当前用户加密，只有同一账户能解开。
# 通道任务以同一用户运行，可直接解密；若换另一个管理员账户执行会解不开，届时会明确报错。
if ($pwd) {
    $secure = ConvertTo-SecureString -String $pwd -AsPlainText -Force
    $payload['passwordDpapi'] = ConvertFrom-SecureString -SecureString $secure
}
Write-Utf8NoBom -Path $cfg -Content ($payload | ConvertTo-Json -Depth 5)

# 收紧 ACL：去掉继承，只留 SYSTEM / Administrators / 本人，避免其他本地用户读到明文密码
try {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $acl = New-Object System.Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule('NT AUTHORITY\SYSTEM', 'FullControl', 'Allow')))
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule('BUILTIN\Administrators', 'FullControl', 'Allow')))
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')))
    Set-Acl -LiteralPath $cfg -AclObject $acl
    Write-Host "配置已写入并收紧权限：$cfg"
} catch {
    # 普通用户没有 SeSecurityPrivilege，改不了 ACL——这是正常现象，不是错误。
    # 提权侧会再收紧一次，这里别用警告语气吓人。
    Write-Host "配置已写入（普通权限下无法收紧文件权限，属正常；提权执行时会再收紧一次）" -ForegroundColor DarkGray
}

$adv = Get-ElevationAdvice

# 通道已装：直接把配置交给它执行并等结果，用户全程不用动手。
if ($adv.Mode -eq 'CHANNEL' -and -not $PrepareOnly) {
    Write-Host ' '
    Write-Host '===== 提权通道就绪：直接执行，不需要任何点击 =====' -ForegroundColor Green
    Write-Host $adv.Hint
    Write-Host ' '
    & (Join-Path $PSScriptRoot 'elevate_channel.ps1') -Trigger -WaitSeconds $WaitSeconds
    exit $LASTEXITCODE
}

Write-Host ' '
Write-Host '===== 接下来只需要一步 ====='
Write-Host $adv.Hint -ForegroundColor Cyan
if ($adv.Launcher) { Write-Host "  启动器：$($adv.Launcher)" }
Write-Host ' '
switch ($Action) {
    'add-user' { Write-Host '双击后执行：建远程账号 / 重置密码并加入远程桌面用户组。' }
    'repair'   { Write-Host '双击后执行：重建补丁计划并以 SYSTEM 权限重放内存补丁。' }
    'restore'  { Write-Host '双击后执行：按最近快照回滚（注销开机任务、清内存补丁、还原注册表、删本次新建账号）。' }
    'uninstall' { Write-Host '双击后执行：回到最早一次部署前的原始状态，并注销提权通道 RdpMulti-Elevated。' }
    default {
        Write-Host '双击后执行：快照 → 开 RDP/防火墙 → 多会话策略 → 定位并打补丁 → 校验 → 建账号。'
        if ($NoAccount) { Write-Host '本轮按 -NoAccount 只打补丁，校验通过后会报 NEED_ACCOUNT；建号还得再用一次 add-user。' -ForegroundColor Yellow }
    }
}
Write-Host '这最后一次双击会顺手装好提权通道，之后所有动作都不再需要点击。'
Write-Host "结果写入 $(Join-Path $cfgDir 'last_run.json')，AI 会读取并接着处理。"
Write-Host "RESULT: READY —— 等待用户双击 run-as-admin.cmd（action=$Action，模式 $($adv.Mode)，静默=$($adv.Silent)）"
exit 0
