<#
.SYNOPSIS
    一键配好连接入口：桌面两个 .rdp 图标 + SimpleRemote 连接列表。不需要管理员。
.DESCRIPTION
    部署完成后的**可选**步骤，不改变任何系统设置，只写当前用户的桌面与凭据。

    做四件事：
      1) 生成「RDP-本机自连.rdp」指向 127.0.0.2 —— 不用第二台电脑就能开第二个会话
      2) 生成「RDP-局域网.rdp」指向本机局域网 IP —— 给另一台设备用
      3) 密码存入当前用户的凭据管理器（DPAPI 加密，仅本用户可解），双击即连、不用每次输
      4) 用 skill 自带的 SimpleRemote 把这两个连接写进它的列表（可 -SkipSimpleRemote 关掉）

    为什么本机自连用 127.0.0.2 而不是 127.0.0.1：mstsc 连 127.0.0.1 会被当成「连自己」而
    拒绝或复用控制台会话；换成回送网段里的另一个地址，系统才认为目标是另一台机器。
.PARAMETER BundlePath
    可选。只有在想用自己手上那份 SimpleRemote 时才传；默认用 skill 自带的
    `assets\SimpleRemote\SimpleRemote.exe`，装完就能用、不需要另外下任何东西。
.PARAMETER KeepPrompt
    不存凭据，连接时自己输密码。
.EXAMPLE
    $env:RDP_PASSWORD='P@ssw0rd'; setup_clients.ps1
.EXAMPLE
    setup_clients.ps1 -SkipSimpleRemote      # 只要桌面图标
.EXAMPLE
    setup_clients.ps1 -BundlePath "D:\my-simpleremote"   # 用自己那份，不用自带的
#>
[CmdletBinding()]
param(
    [string]$Username = 'rdp',
    [string]$Password,
    [string]$HostIP,
    [string]$OutDir,
    [string]$BundlePath,
    [switch]$SkipSimpleRemote,
    [switch]$SkipRdp,
    [switch]$MultiMonitor,
    [switch]$KeepPrompt
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '_common.ps1')

function Say([string]$m) { Write-Host $m }

Say ''
Say '===== 配置一键连接（不改动任何系统设置）====='
Say ''

if (-not $Password -and $env:RDP_PASSWORD) { $Password = $env:RDP_PASSWORD }
if (-not $OutDir) { $OutDir = Join-Path $env:USERPROFILE 'Desktop' }
if (-not $Username) { $Username = 'rdp' }

if (-not $HostIP) {
    $lan = Get-PrimaryLanIPv4
    if ($lan) { $HostIP = $lan.IP }
}
if (-not $HostIP) { Say '提示：没取到局域网 IP，「局域网」那一条会跳过（本机自连不受影响）。' }

$saveCred = ($null -ne $Password) -and (-not $KeepPrompt)
if ($Password) { $env:RDP_PASSWORD = $Password }

# ---------- 1. 桌面图标 ----------
$made = @()
if (-not $SkipRdp) {
    $mk = Join-Path $PSScriptRoot 'make_rdp.ps1'
    $common = @('-Username', $Username)
    if ($MultiMonitor) { $common += '-MultiMonitor' }
    if ($saveCred) { $common += '-SaveCredential' }
    else { $common += '-NoPrompt:$false' }

    $jobs = @()
    $jobs += , (@('-HostIP', '127.0.0.2', '-Name', 'RDP-本机自连') + $common)
    if ($HostIP) { $jobs += , (@('-HostIP', $HostIP, '-Name', 'RDP-局域网') + $common) }

    foreach ($a in $jobs) {
        $full = $a + @('-OutDir', $OutDir)
        & powershell -NoProfile -ExecutionPolicy Bypass -File $mk @full 2>&1 | ForEach-Object { if ($_ -and "$_".Trim()) { Say "  $_" } }
        if ($LASTEXITCODE -ne 0) { Say ("  生成失败（退出码 {0}）：{1}" -f $LASTEXITCODE, ($a -join ' ')) }
    }
    $made = @(Get-ChildItem $OutDir -Filter 'RDP-*.rdp' -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -gt (Get-Date).AddMinutes(-2) })
}

# ---------- 2. SimpleRemote 连接列表 ----------
$srOk = $false
$srNote = ''
if (-not $SkipSimpleRemote) {
    # skill 自带 SimpleRemote，开箱即用；-BundlePath 只在想用别的版本时才传。
    $srExe = Join-Path (Split-Path -Parent $PSScriptRoot) 'assets\SimpleRemote\SimpleRemote.exe'
    if ($BundlePath) {
        $cand = Join-Path $BundlePath 'SimpleRemote.exe'
        if (Test-Path -LiteralPath $cand) { $srExe = $cand }
        else { $srNote = "指定的目录里没有 SimpleRemote.exe，改用 skill 自带的：$BundlePath" }
    }
    if (-not (Test-Path -LiteralPath $srExe)) {
        $srNote = 'skill 自带的 SimpleRemote.exe 不见了（重装一遍 skill 即可），本次跳过连接列表'
        $srExe = $null
    }

    if ($srExe) {
        if (-not $Password) {
            $srNote = 'SimpleRemote 列表要写密码，这次没提供（$env:RDP_PASSWORD），已跳过'
        } else {
            $running = Get-Process -Name 'SimpleRemote' -ErrorAction SilentlyContinue
            if ($running) {
                $srNote = 'SimpleRemote 正在运行，它会独占数据库；关掉后重跑本脚本即可写入列表'
            } else {
                $imp = Join-Path $PSScriptRoot 'simpleremote_import.ps1'
                $tmp = Join-Path $env:TEMP ("rdp_entries_{0}.txt" -f (Get-Random))
                $rows = @('# 由 setup_clients.ps1 生成')
                $rows += ("本机自连|{0}|{1}|127.0.0.2:3389" -f $Username, $Password)
                if ($HostIP) { $rows += ("局域网|{0}|{1}|{2}:3389" -f $Username, $Password, $HostIP) }
                Write-Utf8NoBom -Path $tmp -Content ($rows -join "`r`n")
                try {
                    & powershell -NoProfile -ExecutionPolicy Bypass -File $imp -BundlePath (Split-Path $srExe -Parent) -EntriesFile $tmp 2>&1 |
                        ForEach-Object { if ($_ -and "$_".Trim()) { Say "  $_" } }
                    $srOk = ($LASTEXITCODE -eq 0)
                    if (-not $srOk) { $srNote = "写入连接列表失败（退出码 $LASTEXITCODE）" }
                } finally {
                    [void](Remove-FileBestEffort -Path $tmp)
                }
            }
        }
    }
}

# ---------- 3. 结果 ----------
Say ''
Say '===== 配好了 ====='
Say ''
if ($made.Count -gt 0) {
    Say '桌面多了这些图标，双击就能连：'
    foreach ($f in $made) {
        $label = if ($f.Name -like '*本机自连*') { '不用第二台电脑，直接在本机开第二个会话' } else { '给另一台设备用' }
        Say ("  {0,-22} {1}" -f $f.Name, $label)
    }
    Say ''
    if ($saveCred) { Say '密码已存进凭据管理器（仅当前 Windows 账户可解），双击不用再输。' }
    else { Say '连接时会弹一次登录框，勾上「记住我」下次就不用输了。' }
} elseif (-not $SkipRdp) {
    Say '桌面图标没生成成功，看上面输出。'
}
if ($srOk) {
    # 自带的那份被释放到 LOCALAPPDATA（skill 目录升级会被覆盖，库不能放那儿）。
    # 顺手在桌面留个入口，否则用户不知道去哪打开。
    $localExe = Join-Path $env:LOCALAPPDATA 'RdpMulti\SimpleRemote\SimpleRemote.exe'
    if (Test-Path -LiteralPath $localExe) {
        try {
            $lnk = Join-Path $OutDir 'SimpleRemote 连接列表.lnk'
            $ws = New-Object -ComObject WScript.Shell
            $sc = $ws.CreateShortcut($lnk)
            $sc.TargetPath = $localExe
            $sc.WorkingDirectory = Split-Path $localExe -Parent
            $sc.Description = '远程桌面连接列表（本机自连 / 局域网）'
            $sc.Save()
            Say ''
            Say ("SimpleRemote 的连接列表写好了，桌面也有入口：{0}" -f (Split-Path $lnk -Leaf))
            Say '打开就是两个现成条目，双击即连。'
        } catch {
            Say ''
            Say ("SimpleRemote 的连接列表写好了，入口：{0}" -f $localExe)
        }
    } else {
        Say ''
        Say 'SimpleRemote 的连接列表也写好了。'
    }
} elseif ($srNote) {
    Say ''
    Say ("SimpleRemote：{0}" -f $srNote)
}
Say ''
Say '想换密码：跟我说一声，或重跑本脚本（密码还是走 $env:RDP_PASSWORD）。'
Say '不想要这些图标：直接删桌面上那几个 .rdp 文件即可，不影响远程桌面功能。'
