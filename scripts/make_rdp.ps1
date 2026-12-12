<#
.SYNOPSIS
    生成一份可直接双击使用的 .rdp 连接配置（替代原 SimpleRemote 客户端）。
.DESCRIPTION
    .rdp 是 mstsc 的标准配置文件，Windows 自带支持，也能被 1Remote / mRemoteNG / Royal TS 等客户端导入。
    生成的配置包含：地址端口、账号、多显示器、剪贴板/打印机/驱动器重定向、自动重连、凭据提示策略。
    可选同时生成 .bat 启动器，或把密码写入当前用户的凭据管理器（DPAPI 加密，仅本用户可解）。
.EXAMPLE
    make_rdp.ps1 -HostIP 192.168.31.10 -Username rdpuser
    make_rdp.ps1 -Loopback -Username rdpuser              # 本机自连测试，走 127.0.0.2
    make_rdp.ps1 -HostIP 192.168.31.10 -Username rdpuser -MultiMonitor -WithLauncher
    $env:RDP_PASSWORD='..'; make_rdp.ps1 -HostIP 192.168.31.10 -Username rdpuser -SaveCredential
#>
[CmdletBinding()]
param(
    [string]$HostIP,
    [int]$Port = 3389,
    [string]$Username,
    [string]$Password,
    [string]$OutDir,
    [string]$Name,
    [switch]$Loopback,
    [switch]$MultiMonitor,
    [switch]$WithLauncher,
    [switch]$SaveCredential,
    [switch]$NoPrompt
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

# ---------- 1. 目标地址 ----------
if ($Loopback) {
    # 本机自连：用回送别名绕开控制台会话，范围 127.0.0.2–127.255.255.254
    $HostIP = '127.0.0.2'
} elseif (-not $HostIP) {
    $cand = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
        Where-Object { $_.IPAddress -notmatch '^(127\.|169\.254\.)' -and $_.PrefixOrigin -ne 'WellKnown' } |
        Sort-Object InterfaceMetric | Select-Object -ExpandProperty IPAddress)
    if ($cand.Count -eq 0) {
        Write-Host 'RESULT: NEED_INPUT —— 未指定 -HostIP，且没有可用的局域网 IPv4，请显式传入'
        exit 6
    }
    $HostIP = $cand[0]
    Write-Host "自动选用本机地址: $HostIP（多网卡时请用 -HostIP 指定）"
}
$target = if ($Port -eq 3389) { $HostIP } else { "$HostIP`:$Port" }

if (-not $OutDir) { $OutDir = Join-Path $env:USERPROFILE 'Desktop' }
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
if (-not $Name) { $Name = if ($Username) { "远程桌面-$Username" } else { "远程桌面-$HostIP" } }
$rdpPath = Join-Path $OutDir ($Name + '.rdp')

# ---------- 2. 生成 .rdp ----------
$screen = if ($MultiMonitor) {
    @('screen mode id:i:1', 'use multimon:i:1')
} else {
    @('screen mode id:i:2', 'use multimon:i:0', 'desktopwidth:i:1600', 'desktopheight:i:900')
}

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("full address:s:$target")
if ($Username) { $lines.Add("username:s:$Username") }
foreach ($l in $screen) { $lines.Add($l) }
# 凭据提示策略：i:1 = 连接时弹登录框（首次就能用，输一次可勾「记住我」）；
# i:0 = 不弹框，直接用凭据管理器里存的那份。存了凭据或显式 -NoPrompt 才用 i:0——
# 之前这里写死 i:0，没存过凭据的人双击后只会看到一句「登录失败」，根本不知道要输密码。
$promptLine = if ($NoPrompt -or $SaveCredential) { 'prompt for credentials:i:0' } else { 'prompt for credentials:i:1' }
$body = @(
    'session bpp:i:32'
    'compression:i:1'
    'keyboardhook:i:2'
    'displayconnectionbar:i:1'
    'autoreconnection enabled:i:1'
    'bandwidthautodetect:i:1'
    'networkautodetect:i:1'
    'connection type:i:7'
    'authentication level:i:2'
    'negotiate security layer:i:1'
    $promptLine
    'promptcredentialonce:i:0'
    'enablecredsspsupport:i:1'
    # 体验：保留字体平滑与桌面合成，关掉拖影/动画换流畅度
    'allow font smoothing:i:1'
    'allow desktop composition:i:1'
    'disable wallpaper:i:0'
    'disable full window drag:i:1'
    'disable menu anims:i:1'
    'disable themes:i:0'
    'bitmapcachepersistenable:i:1'
    'videoplaybackmode:i:1'
    # 重定向：剪贴板与打印机开，串口/智能卡关（减少攻击面）
    'audiomode:i:0'
    'audiocapturemode:i:0'
    'redirectclipboard:i:1'
    'redirectprinters:i:1'
    'redirectcomports:i:0'
    'redirectsmartcards:i:0'
    'redirectposdevices:i:0'
    'drivestoredirect:s:'
    'authentication level:i:2'
    # 网关不启用（局域网直连）
    'gatewayhostname:s:'
    'gatewayusagemethod:i:4'
    'gatewaycredentialssource:i:4'
    'gatewayprofileusagemethod:i:0'
    'gatewaybrokeringtype:i:0'
    'remoteapplicationmode:i:0'
    'alternate shell:s:'
    'shell working directory:s:'
)
foreach ($b in $body) { if (-not $lines.Contains($b)) { $lines.Add($b) } }

Set-Content -LiteralPath $rdpPath -Value ($lines -join "`r`n") -Encoding Unicode
Write-Host "已生成连接配置: $rdpPath" -ForegroundColor Green
Write-Host "  目标: $target   账号: $(if ($Username) { $Username } else { '（连接时输入）' })"

# ---------- 3. 可选：启动器 ----------
if ($WithLauncher) {
    $batPath = Join-Path $OutDir ($Name + '.bat')
    $bat = @(
        '@echo off'
        'start "" mstsc "' + $rdpPath + '"'
    ) -join "`r`n"
    # .bat 由 cmd 按系统 OEM 代码页解码，用 UTF-8/ASCII 会让中文路径变成 ?，必须按 OEM 写
    $oem = 936
    try { $oem = [Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage } catch { }
    try {
        $enc = [Text.Encoding]::GetEncoding($oem)
        [IO.File]::WriteAllText($batPath, $bat, $enc)
        Write-Host "已生成双击启动器: $batPath"
    } catch {
        Write-Host "启动器写入失败（OEM 代码页 $oem 不可用），跳过；.rdp 本身可双击打开。" -ForegroundColor Yellow
    }
}

# ---------- 4. 可选：写入凭据管理器 ----------
if ($SaveCredential) {
    $pwd = $Password
    if (-not $pwd -and $env:RDP_PASSWORD) { $pwd = $env:RDP_PASSWORD }
    if (-not $pwd -or -not $Username) {
        Write-Host 'RESULT: NEED_INPUT —— 保存凭据需要 -Username 与密码（-Password 或 $env:RDP_PASSWORD）' -ForegroundColor Yellow
        exit 6
    }
    # TERMSRV 前缀是 mstsc 约定的凭据目标名；存进本用户凭据管理器，DPAPI 加密
    $credTarget = "TERMSRV/$HostIP"
    $ck = Join-Path $env:SystemRoot 'System32\cmdkey.exe'
    if (Test-Path $ck) {
        $r = Invoke-External -FilePath $ck -Arguments @("/generic:$credTarget", "/user:$Username", "/pass:$pwd") -Hidden
        if ($r.ExitCode -eq 0) {
            Write-Host "凭据已存入当前用户的凭据管理器（目标 $credTarget）" -ForegroundColor Green
            Write-Host '  注意：凭据跟随 Windows 账户，换用户或改密码后需重新执行。'
        } else {
            Write-Host "凭据写入失败（退出码 $($r.ExitCode)）：$($r.StdErr)" -ForegroundColor Yellow
            Write-Host '  可直接双击 .rdp，在弹出的登录框里手输一次并勾选「记住我」。'
        }
    } else {
        Write-Host '未找到 cmdkey.exe，跳过凭据写入；连接时手输一次即可。' -ForegroundColor Yellow
    }
}

# ---------- 5. 提示 ----------
Write-Host ''
Write-Host ('打开方式：双击 .rdp，或 mstsc "' + $rdpPath + '"')
if ($Loopback) {
    Write-Host '本机自连用 127.0.0.2 是为了绕开控制台会话；另一端设备连要用本机局域网 IP。' -ForegroundColor Cyan
}
Write-Host "RESULT: OK —— 已生成 $rdpPath"
