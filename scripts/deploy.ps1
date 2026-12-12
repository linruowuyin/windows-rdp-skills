<#
.SYNOPSIS
    兜底部署路径（rdpwrap）：仅在 rdpmulti 不可用时使用。
.DESCRIPTION
    顺序与主路径一致，不跳步：
      1) 快照  2) 关更新（可选）  3) 开远程桌面 + 防火墙  4) 多会话策略
      5) 静默安装 RDP Wrapper  6) 适配 rdpwrap.ini  7) 重启并验证
      8) 验证通过后才建账号（缺信息则输出 NEED_ACCOUNT）  9) 变更报告
    全程纯 PowerShell cmdlet，不依赖被安全软件拦截的 reg.exe/sc.exe；
    代理不硬编码：优先 -Proxy，其次进程环境变量，最后探测本机常见端口。
.EXAMPLE
    deploy.ps1 -Username rdpuser
    deploy.ps1                       # 只装补丁，稍后再建账号
#>
[CmdletBinding()]
param(
    [string]$Username,
    [string]$Password,
    [int]$MaxSessions = 10,
    [switch]$DisableWindowsUpdate,
    [string]$InstallerPath,
    [string]$BundlePath,
    [string]$Proxy
)

$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_snapshot.ps1')
$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
$log = Join-Path $logDir "deploy_$stamp.log"
$backupDir = Join-Path $script:RdpMultiBackupRoot "backup_$stamp"
function Log($m) { Write-SkillLog -Message $m -LogFile $log }
function Fail($m) { Log "ERROR: $m"; throw $m }

# ---------- 0. 权限自提权 ----------
Clear-ProxyEnvDuplicates
if (-not (Ensure-Admin -ScriptPath $PSCommandPath -BoundParams $PSBoundParameters -ChannelAction 'deploy')) { exit }
Log '管理员权限: OK'

# ---------- 1. 参数 ----------
$user = $Username
$pwd = $Password
if (-not $pwd -and $env:RDP_PASSWORD) { $pwd = $env:RDP_PASSWORD; Log '密码取自环境变量 RDP_PASSWORD（不进命令行）' }
if (-not $user) { Log '未提供账号：本轮只装补丁并验证，账号留到下一步建（NEED_ACCOUNT）' }

# ---------- 2. 完整快照（任何改动之前） ----------
New-Item -ItemType Directory -Path $backupDir -Force | Out-Null
Log '创建部署前快照...'
$targets = [ordered]@{
    TerminalServer  = $script:TsKey
    TermService     = 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService'
    RDPPolicy       = $script:RdpPolicyKey
    WinUpdateAU     = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
    SpecialAccounts = $script:SpecialAccountsKey
}
$existed = @{}
foreach ($k in $targets.Keys) {
    $f = Join-Path $backupDir "$k.json"
    $existed[$k] = Save-RegSnapshot -Path $targets[$k] -OutFile $f
    Log ("  快照 {0}: {1}" -f $k, $(if ($existed[$k]) { '已保存' } else { '原本不存在，还原时会删除' }))
}
$bkIni = $false
if (Test-Path $script:RdpWrapIni) { Copy-Item $script:RdpWrapIni "$backupDir\rdpwrap.ini.bak" -Force; $bkIni = $true }
Get-LocalUser | Select-Object Name,Enabled | Export-Csv "$backupDir\users_before.csv" -NoTypeInformation -Encoding UTF8
$rwBefore = Test-Path 'C:\Program Files\RDP Wrapper'
$fwBefore = [bool](Get-NetFirewallRule -DisplayName 'RDP-3389-TCP' -ErrorAction SilentlyContinue)
$svcTypes = @{}
foreach ($s in @('TermService','wuauserv','bits','usosvc','waaSMedicSvc')) {
    $o = Get-Service -Name $s -ErrorAction SilentlyContinue
    if ($o) { $svcTypes[$s] = $o.StartType.ToString() }
}
$manifest = [ordered]@{
    Timestamp=$stamp; TimestampFull=(Get-Date).ToString('o'); Computer=$env:COMPUTERNAME
    Mode='rdpwrap'; Username=$user; UserCreatedByDeploy=$null; AccountStage='pending'
    MaxSessions=$MaxSessions; DisableWindowsUpdate=[bool]$DisableWindowsUpdate
    RdpWrapperInstalledBefore=[bool]$rwBefore; FirewallRuleExistedBefore=[bool]$fwBefore
    RegKeysExisted=$existed; RdpWrapIniExisted=$bkIni; ServiceStartTypes=$svcTypes
    SnapshotEngine='cmdlet'
}
Write-Utf8NoBom -Path "$backupDir\manifest.json" -Content ($manifest | ConvertTo-Json -Depth 10)
Write-Utf8NoBom -Path (Join-Path $script:RdpMultiBackupRoot 'LATEST') -Content $backupDir
Log "快照完成: $backupDir（密码未写入任何文件）"

# ---------- 3. 关更新（可选，先关再破解） ----------
if ($DisableWindowsUpdate) {
    Log '禁用 Windows 自动更新...'
    foreach ($s in 'wuauserv','bits','usosvc','waaSMedicSvc') {
        Set-Service -Name $s -StartupType Disabled -ErrorAction SilentlyContinue
        Stop-Service -Name $s -Force -ErrorAction SilentlyContinue
    }
    $au = $targets.WinUpdateAU
    New-Item -Path $au -Force | Out-Null
    New-ItemProperty -Path $au -Name NoAutoUpdate -Value 1 -PropertyType DWord -Force | Out-Null
    Log '自动更新已禁用'
}

# ---------- 4. 开远程桌面 + 防火墙 ----------
Log '开启远程桌面并放行 3389...'
Set-ItemProperty -Path $script:TsKey -Name fDenyTSConnections -Value 0 -Type DWord
if (-not $fwBefore) {
    New-NetFirewallRule -DisplayName 'RDP-3389-TCP' -Direction Inbound -Protocol TCP -LocalPort 3389 -Action Allow -ErrorAction SilentlyContinue | Out-Null
}
Log '远程桌面已开启，3389 已放行'

# ---------- 5. 多会话策略 ----------
Log "配置多会话 (上限=$MaxSessions, 单会话=禁用)..."
New-Item -Path $script:RdpPolicyKey -Force | Out-Null
New-ItemProperty -Path $script:RdpPolicyKey -Name MaxInstanceCount -Value $MaxSessions -PropertyType DWord -Force | Out-Null
New-ItemProperty -Path $script:RdpPolicyKey -Name fSingleSessionPerUser -Value 0 -PropertyType DWord -Force | Out-Null
Log '多会话策略已写入'

# ---------- 6. 静默安装 RDP Wrapper ----------
Log '静默安装 RDP Wrapper...'
# 优先用用户自备工具包里的安装器（通常比 skill 自带的版本新），其次自带，最后联网下载
$pick = Resolve-RdpwrapInstaller -InstallerPath $InstallerPath -BundlePath $BundlePath -SkillRoot $skillRoot
$installer = $pick.Path
if ($pick.Error) { Fail $pick.Error }

if ($installer) {
    switch ($pick.Source) {
        'explicit' { Log "使用指定安装器: $installer" }
        'bundle'   { Log "使用自备工具包内安装器: $installer" }
        'assets'   { Log "使用 skill 自带安装器: $installer" }
    }
    if ($pick.Version) { Log "安装器版本: $($pick.Version)" }
} else {
    $installer = Join-Path $logDir 'RDPW_Installer.exe'
    $proxyUrl = Get-EffectiveProxy -Explicit $Proxy
    if ($proxyUrl) { Log "使用代理: $proxyUrl" } else { Log '未检测到代理，直连' }
    try {
        $iw = @{ Uri = 'https://github.com/sebaxakerhtc/rdpwrap/releases/download/v1.8.9.9/RDPW_Installer.exe'; OutFile = $installer; UseBasicParsing = $true; TimeoutSec = 120 }
        if ($proxyUrl) { $iw['Proxy'] = $proxyUrl }
        Invoke-WebRequest @iw
        Log '已下载安装器 v1.8.9.9'
    } catch { Fail "安装器下载失败: $($_.Exception.Message)" }
}
$inst = Invoke-External -FilePath $installer -Arguments @('/silent') -Hidden
Log "安装器退出码: $($inst.ExitCode)"
if (-not (Test-Path $script:RdpWrapIni)) { Fail '安装后未找到 rdpwrap.ini（可能被杀毒隔离，查 Windows 安全中心隔离区）' }

# ---------- 7. 智能解析 ini ----------
Log '智能解析 rdpwrap.ini（缓存优先/自动生成偏移）...'
$resolver = Join-Path $PSScriptRoot 'resolve_ini.ps1'
if (Test-Path $resolver) {
    $rp = @()
    if ($Proxy) { $rp += @('-Proxy', $Proxy) }
    try { & $resolver @rp 2>&1 | ForEach-Object { Log $_ } }
    catch { Log "resolve_ini 调用异常: $($_.Exception.Message)" }
} else {
    Log '未找到 resolve_ini.ps1，回退到社区 ini 整份替换'
    $proxyUrl = Get-EffectiveProxy -Explicit $Proxy
    $tmpIni = Join-Path $logDir 'rdpwrap_latest.ini'
    try {
        $iw = @{ Uri = 'https://raw.githubusercontent.com/sebaxakerhtc/rdpwrap.ini/master/rdpwrap.ini'; OutFile = $tmpIni; UseBasicParsing = $true; TimeoutSec = 60 }
        if ($proxyUrl) { $iw['Proxy'] = $proxyUrl }
        Invoke-WebRequest @iw
        if ((Get-Item $tmpIni).Length -gt 1000) { Copy-Item $tmpIni $script:RdpWrapIni -Force; Log 'ini 已整份替换(回退)' }
    } catch { Log "社区 ini 下载失败: $($_.Exception.Message)" }
}

# ---------- 8. 重启并验证（通过才建账号） ----------
Log '重启 TermService 并验证...'
Stop-Service TermService -Force -ErrorAction SilentlyContinue
Start-Service TermService -ErrorAction SilentlyContinue

$dll = Get-TermsrvInfo
$svcDll = (Get-ItemProperty $script:TermSvcParamsKey -Name ServiceDll -ErrorAction SilentlyContinue).ServiceDll
$iniText = Get-Content $script:RdpWrapIni -Raw -ErrorAction SilentlyContinue
# ini 按 VS_FIXEDFILEINFO 索引（如 9549），不是资源串（9949）；且必须带齐偏移
$binVer = if ($dll) { $dll.BinaryVersion } else { '' }
$resVer = if ($dll) { $dll.ResourceVersion } else { '' }
$buildMatch = Test-IniSection -IniText $iniText -Version $binVer -RequireOffsets
$svc = Get-Service TermService
$listen = Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction SilentlyContinue

Log "ServiceDll: $svcDll"
Log "termsrv.dll: 资源 $resVer / 二进制 $binVer"
Log "ini 含本机版本: $buildMatch（段 [$binVer] 且带 SingleUser/DefPolicy 偏移）"
Log "TermService: $($svc.Status)；3389 监听: $([bool]$listen)"

$patchOk = ($buildMatch -and $svc.Status -eq 'Running' -and [bool]$listen)
if (-not $patchOk) {
    if (-not $buildMatch) { Log 'RESULT: NEED_INI —— 运行 resolve_ini.ps1 自动生成偏移（缓存优先，通常秒级）' }
    else { Log 'RESULT: CHECK —— 服务/端口异常，运行 rdp_status.ps1 看详情' }
    Log '补丁未通过校验，本轮不建账号（避免建了用户却连不上）'
    Log "快照目录: $backupDir（回滚: restore.ps1 -Force）"
    Log "日志: $log"
    $reportScript = Join-Path $PSScriptRoot 'deploy_report.ps1'
    if (Test-Path $reportScript) { try { & $reportScript -BackupDir $backupDir } catch { Log "变更报告生成失败: $($_.Exception.Message)" } }
    exit 5
}
Log '补丁已生效，进入建账号步骤'

# ---------- 9. 建远程账号（补丁通过之后） ----------
$accountCreated = $false
$userWasNew = $false
if (-not $user) {
    Log 'RESULT: NEED_ACCOUNT —— 补丁已生效，但还没提供账号；现在向用户收集后执行 maintain.ps1 -Action add-user -Username <名>'
} elseif (-not $pwd) {
    Log 'RESULT: NEED_ACCOUNT —— 补丁已生效，但缺少密码；收集后执行 maintain.ps1 -Action add-user'
} else {
    Log "建远程账号 $user ..."
    $secPwd = ConvertTo-SecureString $pwd -AsPlainText -Force
    $userWasNew = -not [bool](Get-LocalUser -Name $user -ErrorAction SilentlyContinue)
    if ($userWasNew) {
        New-LocalUser -Name $user -Password $secPwd -PasswordNeverExpires:$true -AccountNeverExpires | Out-Null
        Log "用户 $user 已创建（密码永不过期）"
    } else {
        Set-LocalUser -Name $user -Password $secPwd -PasswordNeverExpires:$true
        Log "账号 $user 已存在，密码已重置为本次提供的值"
    }
    Add-LocalGroupMember -Group 'Remote Desktop Users' -Member $user -ErrorAction SilentlyContinue
    $accountCreated = [bool](Get-LocalUser -Name $user -ErrorAction SilentlyContinue)
    Log "用户 $user 已加入远程桌面用户组"
    if (Set-LocalAccountHidden -Name $user) {
        Log "账号 $user 已从登录界面隐藏（远程连接时手输用户名即可）"
    } else {
        Log "警告：未能把 $user 从登录界面隐藏，不影响远程连接" 'WARN'
    }

    $mp = Join-Path $backupDir 'manifest.json'
    try {
        $mf = Get-Content $mp -Raw -Encoding UTF8 | ConvertFrom-Json
        $mf.Username = $user
        $mf.UserCreatedByDeploy = $userWasNew
        $mf.AccountStage = $(if ($accountCreated) { 'done' } else { 'failed' })
        Write-Utf8NoBom -Path $mp -Content ($mf | ConvertTo-Json -Depth 10)
    } catch { Log "manifest 更新失败: $($_.Exception.Message)" }
}

# ---------- 10. 结果 ----------
$ip = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' } | Select-Object -ExpandProperty IPAddress)
Log '===== 部署结果 ====='
Log "远程桌面开关      : $((Get-ItemProperty $script:TsKey).fDenyTSConnections -eq 0)"
Log "TermService       : $((Get-Service TermService).Status)"
Log "ServiceDll        : $svcDll"
Log "3389 监听         : $([bool]$listen)"
Log "ini 含本机版本    : $buildMatch"
if ($user) { Log "远程账号          : $user（已建: $accountCreated）" }
if ($ip.Count -gt 0) { Log "连接地址          : $($ip -join ' / ') :3389" }
if ($accountCreated) { Log 'RESULT: PASS —— 补丁生效且账号就绪' }
else { Log 'RESULT: PARTIAL —— 补丁已生效，账号未就绪（见 NEED_ACCOUNT）' }

Log "快照目录: $backupDir  （回滚: powershell -File restore.ps1 -Force）"
Log "日志: $log"

# ---------- 11. 变更报告 ----------
Log ''
Log '生成变更报告（改了什么 / 后果 / 未成功项）...'
$reportScript = Join-Path $PSScriptRoot 'deploy_report.ps1'
if (Test-Path $reportScript) {
    try { & $reportScript -BackupDir $backupDir } catch { Log "变更报告生成失败: $($_.Exception.Message)" }
}
