# 离线本地部署（不依赖 agent）

<#
.SYNOPSIS
    人工双击部署入口：问账号密码，跑部署，给出连接方式。全程不需要 agent。
.DESCRIPTION
    和 agent 路径的区别只有两处：参数用问的，输出用人话。
    底层还是 deploy_rdpmulti.ps1，同一套快照、校验、报告。
    离线可用——补丁点、PDB、安装器都在 assets/ 里。
    界面语言跟随系统区域：中文系统显示中文，其他显示英文（RDP_SKILL_LANG 可强制）。
#>
[CmdletBinding()]
param(
    [string]$Username,
    [switch]$Repair
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')

function Say([string]$Text, [string]$Color = 'Gray') { Write-Host $Text -ForegroundColor $Color }
function Head([string]$Text) {
    Write-Host ''
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ('  ' + ('─' * [Math]::Max(10, $Text.Length + 2))) -ForegroundColor DarkGray
}
# 非交互场景（被 agent 或计划任务调起）下 Read-Host 会抛错，暂停不该把流程带崩
function Pause([string]$Prompt = 'Press Enter to continue') {
    try { [void](Read-Host $Prompt) } catch { }
}

# ---------- 0. 场景守卫 ----------
# 这个脚本要人坐在电脑前输密码。被 agent 或计划任务调起时没有 stdin，
# 与其在 Read-Host 上崩掉，不如直接说清楚该走哪条路。
if (([Console]::IsInputRedirected -or -not [Environment]::UserInteractive) -and -not $Username) {
    Write-Host (T '这是给人双击用的交互流程。无人值守请直接调用：' 'This is the interactive flow for a person at the keyboard. For unattended use, call:') -ForegroundColor Yellow
    Write-Host '  $env:RDP_PASSWORD="<password>"; scripts\deploy_rdpmulti.ps1 -Username <name>' -ForegroundColor Yellow
    exit 1
}

# ---------- 1. 权限 ----------
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Say ''
    Say (T '  需要管理员权限。' '  Administrator rights required.') 'Yellow'
    Say (T '  请关掉这个窗口，双击仓库根目录的「部署.cmd」，它会自己弹 UAC。' '  Close this window and double-click 部署.cmd in the repository root; it raises UAC for you.') 'Yellow'
    Say ''
    Pause (T '按回车退出' 'Press Enter to exit')
    exit 1
}

# ---------- 2. 现状 ----------
Head (T '这台机器当前是什么状态' 'Current state of this machine')
$deny = $null; $max = $null; $port = $false
try { $deny = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -EA Stop).fDenyTSConnections } catch { }
try { $max = (Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' -Name MaxInstanceCount -EA Stop).MaxInstanceCount } catch { }
$port = [bool](Get-NetTCPConnection -LocalPort 3389 -State Listen -EA SilentlyContinue)

$label1 = if ($script:SkillLang -eq 'en') { 'Remote Desktop    ' } else { '远程桌面          ' }
$label2 = if ($script:SkillLang -eq 'en') { 'Session limit     ' } else { '并发会话上限      ' }
$label3 = if ($script:SkillLang -eq 'en') { 'Port 3389         ' } else { '3389 监听         ' }
Say "  $label1 $(if ($deny -eq 0) { T '已开启' 'enabled' } else { T '关闭' 'disabled' })"
Say "  $label2 $(if ($max) { $max } else { T '未配置（只能一个远程会话）' 'not set (one remote session only)' })"
Say "  $label3 $(if ($port) { T '是' 'listening' } else { T '否' 'not listening' })"

if ($max -and $port -and -not $Repair) {
    Say ''
    Say (T '  看起来已经部署过了。' '  Looks like this machine is already deployed.') 'Yellow'
    $again = Read-Host (T '  要重新部署一遍吗？(y/N)' '  Deploy again? (y/N)')
    if ($again -notmatch '^[Yy]') { Say (T '  已取消。' '  Cancelled.'); Pause (T '按回车退出' 'Press Enter to exit'); exit 0 }
}

# ---------- 3. 账号密码 ----------
Head (T '远程账号' 'Remote account')
if (-not $Username) {
    $answer = Read-Host (T '  账号名（直接回车用 rdp）' '  Account name (Enter for "rdp")')
    $Username = if ([string]::IsNullOrWhiteSpace($answer)) { 'rdp' } else { $answer.Trim() }
}

$existing = Get-LocalUser -Name $Username -ErrorAction SilentlyContinue
if ($existing) {
    Say (T "  账号 $Username 已存在，本次会重置密码并设为永不过期。" "  Account $Username exists. Its password will be reset and set to never expire.")
} else {
    Say (T "  将新建本地账号 $Username（只加入 Remote Desktop Users，不含管理员）。" "  A local account $Username will be created (Remote Desktop Users only, no admin).")
}

Say ''
Say (T '  这个密码用于远程连接，请记好。建议 12 位以上。' '  This password is what you will connect with. At least 12 characters is a good idea.')
$pw1 = $null; $pw2 = $null
while ($true) {
    # 没有可用的控制台时（被 agent 或服务调起），Read-Host 会直接抛错。
    # 这里兜住并给出无人值守的正确调用方式，而不是甩一段异常堆栈。
    try {
        $pw1 = Read-Host (T "  为 $Username 设置密码" "  Password for $Username") -AsSecureString
    } catch {
        Say ''
        Say (T '  当前没有可用的控制台输入，无法询问密码。' '  No console input available, cannot prompt for a password.') 'Yellow'
        Say (T '  这个脚本要人坐在电脑前操作。无人值守请改用：' '  This script needs a person at the keyboard. For unattended use, call:') 'Yellow'
        Say '    $env:RDP_PASSWORD="<password>"; scripts\deploy_rdpmulti.ps1 -Username <name>' 'Yellow'
        exit 1
    }
    $b1 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($pw1)
    try { $plainLen = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b1).Length } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b1) }
    if ($plainLen -lt 8) { Say (T '  太短了，至少 8 位。' '  Too short, 8 characters minimum.') 'Yellow'; continue }

    $pw2 = Read-Host (T '  再输一次确认' '  Confirm the password') -AsSecureString
    $b1 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($pw1)
    $b2 = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($pw2)
    try {
        $s1 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b1)
        $s2 = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b2)
    } finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b1)
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b2)
    }
    if ($s1 -ne $s2) { Say (T '  两次输入不一致，重来。' '  The two entries differ, try again.') 'Yellow'; continue }
    $plain = $s1
    break
}

# ---------- 4. 部署 ----------
Head (T '开始部署' 'Deploying')
Say (T '  会先给系统拍快照，然后开远程桌面、放行 3389、配置多会话、打内存补丁。' '  A snapshot is taken first, then Remote Desktop is enabled, port 3389 opened, session policy set and the patch applied.')
Say (T '  中途不需要你操作，大概一两分钟。' '  No further input needed. Takes a minute or two.')
Say ''

# 密码只走环境变量，不进命令行
$env:RDP_PASSWORD = $plain
$plain = $null

$deployArgs = @{ Username = $Username }
if ($Repair) { $deployArgs.Repair = $true }

& (Join-Path $root 'scripts\deploy_rdpmulti.ps1') @deployArgs
$code = $LASTEXITCODE
$env:RDP_PASSWORD = $null

# ---------- 5. 结果 ----------
Head (T '结果' 'Result')
if ($code -eq 0) {
    $ip = (Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
           Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' -and $_.InterfaceAlias -notmatch 'Loopback' } |
           Sort-Object -Property { if ($_.InterfaceAlias -match 'Wi-?Fi|WLAN') { 0 } else { 1 } } |
           Select-Object -First 1).IPAddress
    if (-not $ip) { $ip = '<LAN IP>' }

    Say (T '  装好了。' '  Done.') 'Green'
    Say ''
    Say (T '  远程连接：在另一台设备的「运行」(Win+R) 里输入 mstsc' '  To connect: press Win+R on another device and type mstsc')
    Say "            $(T '地址  ' 'Address ') $ip"
    Say "            $(T '账号  ' 'Account ') $Username"
    Say (T '            密码    刚才设的那个' '            Password the one you just set')
    Say ''
    Say (T '  本机开第二个桌面：双击桌面上的「RDP-本机自连.rdp」，' '  Second desktop here: double-click "RDP-本机自连.rdp" on the desktop,')
    Say (T '  或者直接 mstsc 连 127.0.0.2，账号密码同上。' '  or point mstsc at 127.0.0.2 with the same account.')
    Say ''
    Say (T '  重启后补丁会自动恢复，不用重来一遍。' '  The patch is re-applied automatically after a reboot.')
} else {
    Say (T '  没装成。' '  Deployment failed.') 'Red'
    Say ''
    Say (T "  退出码 $code。日志和变更报告在：" "  Exit code $code. Logs and the change report are in:")
    Say "    $(Join-Path $root 'logs')"
    Say ''
    Say (T '  把 logs 里最新的那份报告发出去（或贴到 GitHub issue），里面已经去掉了密码。' '  Share the newest report from logs, or attach it to a GitHub issue. It contains no password.')
}

Say ''
Say (T '  撤销部署：双击「撤销部署.cmd」' '  Undo: double-click 撤销部署.cmd')
Say ''
Pause (T '按回车关闭' 'Press Enter to close')
