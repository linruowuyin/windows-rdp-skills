<#
.SYNOPSIS
    把远程桌面账号写入 SimpleRemote（1.3.x）的连接列表。

.DESCRIPTION
    SimpleRemote 的连接数据存在 LiteDB 单文件库里（RemoteItems.db），
    默认密码硬编码在程序里，因此可以在不启动 GUI 的情况下离线写入。

    本脚本从 SimpleRemote.exe 内部无损提取 LiteDB.dll 与内置空库模板，
    不下载任何第三方文件、不修改 exe。

.PARAMETER BundlePath
    可选。默认用 skill 自带的 assets\SimpleRemote\SimpleRemote.exe；
    只有想用自己手上另一份（版本可能更新）时才传，可以是目录或 exe 路径。

.PARAMETER Entries
    连接项，格式 "名称|用户名|密码"，可重复传入。
    例：-Entries "本机-admin|Administrator|Pass@123"

.PARAMETER Server
    RDP 目标，支持 host 或 host:port。默认自动取本机首选局域网 IPv4。

.PARAMETER Port
    未在 Server 中指定端口时使用，默认 3389。

.PARAMETER DbPassword
    仅在用户给 SimpleRemote 设过数据库密码时需要。脚本会按程序同样的
    算法（MD5 + GB2312 小写十六进制）换算。

.PARAMETER Destination
    显式指定 RemoteItems.db 路径，跳过自动探测。

.PARAMETER ListOnly
    只列出当前库里的连接，不写入。

.PARAMETER Force
    即使 SimpleRemote 正在运行也继续（默认会拒绝，因为库文件被独占）。

.EXAMPLE
    .\simpleremote_import.ps1 `
        -Entries "本机-张三|zhangsan|Test@1234","本机-李四|lisi|Test@5678"

.EXAMPLE
    .\simpleremote_import.ps1 -ListOnly
#>
[CmdletBinding()]
param(
    [string]$BundlePath,
    [string[]]$Entries,
    [string]$EntriesFile,
    [string]$Server,
    [int]$Port = 3389,
    [string]$DbPassword,
    [string]$Destination,
    [switch]$ListOnly,
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Script:DefaultDbPassword = '08817334c6451b95b0097de95d0bb953'
$Script:WorkDir = Join-Path $env:TEMP ('srimport_' + [guid]::NewGuid().ToString('N').Substring(0, 8))

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $color = switch ($Level) {
        'OK'    { 'Green' }
        'WARN'  { 'Yellow' }
        'ERROR' { 'Red' }
        default { 'Gray' }
    }
    Write-Host ("[{0}] {1}" -f $Level, $Message) -ForegroundColor $color
}

function Fail {
    param([string]$Code, [string]$Message)
    Write-Log $Message 'ERROR'
    Write-Output ("RESULT: {0}" -f $Code)
    exit 1
}

function Get-SrDbPassword {
    # 与 CommonServices.GetStringMd5 一致：MD5(GB2312) 小写 hex
    param([string]$Plain)
    if ([string]::IsNullOrEmpty($Plain)) { return $Script:DefaultDbPassword }
    $md5 = [System.Security.Cryptography.MD5]::Create()
    try {
        $bytes = $md5.ComputeHash([System.Text.Encoding]::GetEncoding(936).GetBytes($Plain))
    } finally { $md5.Dispose() }
    return (($bytes | ForEach-Object { $_.ToString('x2') }) -join '')
}

function ConvertTo-JsonString {
    param([string]$Value)
    if ($null -eq $Value) { return 'null' }
    return ($Value | ConvertTo-Json -Compress)
}

function Resolve-SimpleRemoteExe {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) {
        # 自带优先：assets 里随包带了一份，装完就能用，不再要求用户自备第三方工具包。
        # 不再自动去 Downloads 里翻——「碰巧翻到别的版本」比「找不到」更难解释。
        $skillRoot = Split-Path -Parent $PSScriptRoot
        foreach ($c in @(
            (Join-Path $skillRoot 'assets\SimpleRemote\SimpleRemote.exe'),
            (Join-Path $skillRoot 'assets\SimpleRemote.exe')
        )) {
            if (Test-Path -LiteralPath $c) { return (Resolve-Path $c).Path }
        }
        Fail 'NEED_INPUT' 'skill 自带的 assets\SimpleRemote\SimpleRemote.exe 不见了（重新装一遍 skill 即可），或用 -BundlePath 指定。'
    }
    if (-not (Test-Path $Path)) { Fail 'NEED_INPUT' "路径不存在：$Path" }
    $item = Get-Item $Path
    if ($item.PSIsContainer) {
        $exe = Get-ChildItem $item.FullName -Filter 'SimpleRemote.exe' -Recurse -ErrorAction SilentlyContinue |
               Select-Object -First 1
        if (-not $exe) { Fail 'NEED_INPUT' "在 $Path 下找不到 SimpleRemote.exe。" }
        return $exe.FullName
    }
    if ($item.Name -ne 'SimpleRemote.exe') { Fail 'NEED_INPUT' "指定文件不是 SimpleRemote.exe：$($item.Name)" }
    return $item.FullName
}

# 自带的那份 exe 只是「安装介质」：先落到用户目录再使用。
# assets 属于 skill 本体，升级（git pull / 重装）时会被整个覆盖，连接库放在那里会一起丢；
# LOCALAPPDATA 才是稳定位置。
function Initialize-SimpleRemoteLocal {
    param([string]$SourceExe)
    $assets = Join-Path (Split-Path -Parent $PSScriptRoot) 'assets\SimpleRemote'
    if (-not $SourceExe.ToLower().StartsWith($assets.ToLower())) { return $SourceExe }
    $localDir = Join-Path $env:LOCALAPPDATA 'RdpMulti\SimpleRemote'
    $localExe = Join-Path $localDir 'SimpleRemote.exe'
    $copy = $true
    if (Test-Path -LiteralPath $localExe) {
        if ((Get-Item -LiteralPath $SourceExe).Length -eq (Get-Item -LiteralPath $localExe).Length) { $copy = $false }
    }
    if ($copy) {
        New-Item -ItemType Directory -Path $localDir -Force | Out-Null
        Copy-Item -LiteralPath $SourceExe -Destination $localExe -Force
        Write-Log "已把 SimpleRemote 释放到用户目录（升级 skill 不影响连接列表）：$localDir"
    }
    return $localExe
}

function Get-SimpleRemoteDataDir {
    param([string]$ExePath)
    # 与 UserSettings.Init 的探测顺序一致（程序从后往前找，先命中者生效）
    $exeDir = Split-Path $ExePath -Parent
    $candidates = @(
        (Join-Path $exeDir 'Data'),
        (Join-Path $env:APPDATA 'SimpleRemote'),
        (Join-Path $env:ProgramData 'SimpleRemote')
    )
    foreach ($dir in $candidates) {
        if (Test-Path (Join-Path $dir 'RemoteItems.db')) { return $dir }
    }
    return (Join-Path $exeDir 'Data')
}

function Initialize-UserSettingsXml {
    param([string]$Dir)
    $xml = Join-Path $Dir 'UserSettings.xml'
    if (Test-Path $xml) { return }
    $content = @'
<?xml version="1.0" encoding="utf-8"?>
<Settings>
  <General TrayIcon="false" NewAppDataLocation="2" />
  <UserHabits MainWindow_Width="1100" MainWindow_Height="760" MainWindow_Maximize="false" Home_IsPaneOpen="true" HomeRemoteTreeView_Width="270" FinalCheckDateTime="2099.12.31">
    <RemoteTreeView />
  </UserHabits>
</Settings>
'@
    [System.IO.File]::WriteAllText($xml, $content, (New-Object System.Text.UTF8Encoding($false)))
    Write-Log "已生成配置文件：$xml" 'INFO'
}

function Extract-FromExe {
    param([string]$ExePath, [string]$OutDir)
    New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

    $ro = [System.Reflection.Assembly]::ReflectionOnlyLoadFrom($ExePath)
    $names = $ro.GetManifestResourceNames()

    # 1) LiteDB.dll
    $liteName = $names | Where-Object { $_ -eq 'costura.litedb.dll.compressed' } | Select-Object -First 1
    if (-not $liteName) {
        Fail 'NOT_LITEDB' '该 SimpleRemote 不是 Costura 单文件版，或内嵌资源名已变化；请改用 -Destination 指向现成库。'
    }
    $litePath = Join-Path $OutDir 'litedb.dll'
    $src = $ro.GetManifestResourceStream($liteName)
    $ds = New-Object System.IO.Compression.DeflateStream($src, [System.IO.Compression.CompressionMode]::Decompress)
    $fs = [System.IO.File]::Create($litePath)
    try { $ds.CopyTo($fs) } finally { $fs.Dispose(); $ds.Dispose(); $src.Dispose() }
    Write-Log ("已提取 LiteDB：" + $litePath) 'OK'

    # 2) 内置空库模板
    $tplPath = $null
    $resName = $names | Where-Object { $_ -eq 'SimpleRemote.Properties.Resources.resources' } | Select-Object -First 1
    if ($resName) {
        $rs = $ro.GetManifestResourceStream($resName)
        $reader = New-Object System.Resources.ResourceReader($rs)
        try {
            foreach ($entry in $reader) {
                if ($entry.Key -eq 'RemoteItems') {
                    $tplPath = Join-Path $OutDir 'template.db'
                    [System.IO.File]::WriteAllBytes($tplPath, [byte[]]$entry.Value)
                    break
                }
            }
        } finally { $reader.Close(); $rs.Dispose() }
    }
    if (-not $tplPath) { Fail 'NO_TEMPLATE' '未能从 exe 提取内置空库模板（程序版本可能不同）。' }
    Write-Log ("已提取空库模板：" + $tplPath) 'OK'

    return @{ LiteDb = $litePath; Template = $tplPath }
}

function Open-SrDatabase {
    param([string]$LiteDll, [string]$DbFile, [string]$Password)

    $asm = [System.Reflection.Assembly]::LoadFrom($LiteDll)
    $tDb = $asm.GetType('LiteDB.LiteDatabase')
    if (-not $tDb) { Fail 'LITEDB_BROKEN' '提取出的 LiteDB.dll 无法加载 LiteDatabase 类型。' }
    try {
        return [Activator]::CreateInstance($tDb, @("Filename=$DbFile;Password=$Password", $null, $null))
    } catch {
        $inner = $_.Exception.InnerException
        $msg = if ($inner) { $inner.Message } else { $_.Exception.Message }
        Fail 'NEED_DBPASSWORD' ("打开数据库失败（可能设过自定义密码）：" + $msg)
    }
}

function Get-DefaultRdpSettingJson {
    param($Db)
    $col = $Db.GetCollection('Setting_rdp')
    $doc = $null
    foreach ($id in @('default', '0001')) {
        $doc = $col.FindById($id)
        if ($doc) { break }
    }
    if (-not $doc) { Fail 'NO_TEMPLATE_SETTING' '库里找不到 RDP 默认设置（default / 0001），无法克隆。' }
    return [LiteDB.JsonSerializer]::Serialize($doc)
}

function Add-SrConnection {
    param($Db, [string]$Name, [string]$User, [string]$PlainPassword, [string]$Target)

    $uuid = [guid]::NewGuid().ToString()
    $json = '{"_id":' + (ConvertTo-JsonString $uuid) + ',"ParentId":"","Type":1,"Name":' + (ConvertTo-JsonString $Name) +
            ',"Server":' + (ConvertTo-JsonString $Target) + ',"UserName":' + (ConvertTo-JsonString $User) +
            ',"Password":' + (ConvertTo-JsonString $PlainPassword) + ',"IsExpander1":true,"IsExpander2":false' +
            ',"ExternalWindowWidth":0.0,"ExternalWindowHeight":0.0,"ExternalIsMaximize":false}'

    $doc = [LiteDB.JsonSerializer]::Deserialize($json).AsDocument
    $null = $Db.GetCollection('RemoteLink').Insert($doc)

    # 克隆默认 RDP 设置，保证条目有可用的分辨率/性能参数
    $setJson = $Script:DefaultRdpSettingJson
    $setJson = $setJson.Replace('"_id":"' + $Script:DefaultRdpSettingId + '"', '"_id":"' + $uuid + '"')
    $setDoc = [LiteDB.JsonSerializer]::Deserialize($setJson).AsDocument
    $null = $Db.GetCollection('Setting_rdp').Insert($setDoc)

    return $uuid
}

# ---------------- 主流程 ----------------
try {
    Write-Log '== SimpleRemote 连接项写入 ==' 'INFO'

    if (-not $ListOnly -and -not $Entries -and -not $EntriesFile) {
        Fail 'NEED_INPUT' '未提供账号。用 -Entries "名称|用户名|密码" 或 -EntriesFile accounts.txt。'
    }

    # 从文件读取（推荐：规避命令行引号/逗号转义问题）
    if ($EntriesFile) {
        if (-not (Test-Path $EntriesFile)) { Fail 'NEED_INPUT' "账号文件不存在：$EntriesFile" }
        $Entries = @(
            Get-Content $EntriesFile -Encoding UTF8 |
                ForEach-Object { $_.Trim() } |
                Where-Object { $_ -and -not $_.StartsWith('#') }
        )
        Write-Log ("从文件读取 {0} 条账号：{1}" -f $Entries.Count, $EntriesFile) 'INFO'
    }

    # powershell -File 传数组时会退化成单字符串，这里做一次兜底拆分
    if ($Entries -and $Entries.Count -eq 1 -and $Entries[0] -match ',') {
        $split = @($Entries[0] -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (($split | Where-Object { ($_ -split '\|').Count -ge 3 }).Count -eq $split.Count) {
            $Entries = $split
            Write-Log '检测到逗号分隔的多个条目，已自动拆分' 'INFO'
        }
    }

    # 1. 定位 exe
    $exePath = $null
    if ($Destination -and (Test-Path $Destination)) {
        $exePath = $null
        $dataDir = Split-Path $Destination -Parent
        Write-Log "使用指定数据库：$Destination" 'INFO'
    } else {
        $exePath = Resolve-SimpleRemoteExe -Path $BundlePath
        $exePath = Initialize-SimpleRemoteLocal -SourceExe $exePath
        Write-Log "SimpleRemote：$exePath" 'OK'
        $dataDir = Get-SimpleRemoteDataDir -ExePath $exePath
    }
    $dbPath = if ($Destination) { $Destination } else { Join-Path $dataDir 'RemoteItems.db' }

    # 2. 运行中拒绝写
    $proc = Get-Process -Name 'SimpleRemote' -ErrorAction SilentlyContinue
    if ($proc -and -not $Force) {
        Fail 'NEED_CLOSE' "SimpleRemote 正在运行（PID $($proc.Id -join ',')），请先完全退出再执行。"
    }

    # 3. 提取组件
    $pieces = Extract-FromExe -ExePath $exePath -OutDir $Script:WorkDir

    # 4. 库不存在则用模板初始化（只读位置自动回落 ProgramData）
    try {
        New-Item -ItemType Directory -Force -Path $dataDir -ErrorAction Stop | Out-Null
    } catch {
        $fallback = Join-Path $env:ProgramData 'SimpleRemote'
        Write-Log ("目标目录不可写（{0}），回落到 {1}" -f $dataDir, $fallback) 'WARN'
        $dataDir = $fallback
        $dbPath = Join-Path $dataDir 'RemoteItems.db'
        New-Item -ItemType Directory -Force -Path $dataDir -ErrorAction Stop | Out-Null
    }
    Initialize-UserSettingsXml -Dir $dataDir
    if (-not (Test-Path $dbPath)) {
        Copy-Item $pieces.Template $dbPath -Force
        Write-Log "已用内置模板新建数据库：$dbPath" 'OK'
    }

    # 5. 开库
    $pw = Get-SrDbPassword -Plain $DbPassword
    $db = Open-SrDatabase -LiteDll $pieces.LiteDb -DbFile $dbPath -Password $pw
    Write-Log '数据库已打开' 'OK'

    $Script:DefaultRdpSettingJson = Get-DefaultRdpSettingJson -Db $db
    $Script:DefaultRdpSettingId = if ($Script:DefaultRdpSettingJson -match '"_id":"([^"]+)"') { $Matches[1] } else { '0001' }

    if ($ListOnly) {
        Write-Log '-- 现有连接 --' 'INFO'
        $count = 0
        foreach ($d in $db.GetCollection('RemoteLink').FindAll()) {
            $count++
            Write-Host ("  {0,-24} {1,-22} {2}" -f $d['Name'].RawValue, $d['Server'].RawValue, $d['UserName'].RawValue)
        }
        if ($count -eq 0) { Write-Host '  （空）' }
        $db.Dispose()
        Write-Output ("RESULT: OK ({0} 条)" -f $count)
        exit 0
    }

    # 6. 备份
    $backup = "$dbPath.bak_" + (Get-Date -Format 'yyyyMMdd_HHmmss')
    Copy-Item $dbPath $backup -Force
    Write-Log "已备份：$backup" 'OK'

    # 7. 解析目标地址
    $targetHost = $Server
    if ([string]::IsNullOrWhiteSpace($targetHost)) {
        $ip = Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
              Where-Object {
                  $_.IPAddress -notlike '127.*' -and
                  $_.IPAddress -notlike '169.254*' -and
                  $_.InterfaceAlias -notmatch 'vEthernet|VMware|Loopback|WSL'
              } | Select-Object -First 1
        if ($ip) { $targetHost = $ip.IPAddress } else { $targetHost = '127.0.0.1' }
    }
    if ($targetHost -notmatch ':\d+$') { $targetHost = "$targetHost`:$Port" }
    Write-Log "目标地址：$targetHost" 'INFO'

    # 8. 写入
    $existing = @{}
    foreach ($d in $db.GetCollection('RemoteLink').FindAll()) {
        $existing[[string]$d['Name'].RawValue] = $true
    }

    $added = 0; $skipped = 0
    foreach ($raw in $Entries) {
        $parts = $raw -split '\|', 4
        if ($parts.Count -lt 3) {
            Write-Log "跳过格式不正确的条目：$raw（应为 名称|用户名|密码）" 'WARN'
            $skipped++
            continue
        }
        $name = $parts[0].Trim()
        $user = $parts[1].Trim()
        $pwd = $parts[2]
        $srv = if ($parts.Count -ge 4 -and $parts[3].Trim()) { $parts[3].Trim() } else { $targetHost }

        if ($existing.ContainsKey($name)) {
            Write-Log "已存在同名条目，跳过：$name" 'WARN'
            $skipped++
            continue
        }

        $id = Add-SrConnection -Db $db -Name $name -User $user -PlainPassword $pwd -Target $srv
        Write-Log ("已写入：{0} ({1} @ {2})" -f $name, $user, $srv) 'OK'
        $existing[$name] = $true
        $added++
    }

    # 9. 读回校验
    $verified = 0
    $names = @()
    foreach ($d in $db.GetCollection('RemoteLink').FindAll()) {
        $verified++
        $names += [string]$d['Name'].RawValue
    }
    $db.Dispose()

    Write-Host ''
    Write-Log ('库内现有 {0} 条连接：{1}' -f $verified, ($names -join '、')) 'OK'
    Write-Log ('本次新增 {0} 条，跳过 {1} 条' -f $added, $skipped) 'OK'
    Write-Log "数据库：$dbPath" 'INFO'
    Write-Log "备份：$backup" 'INFO'

    Write-Output ("RESULT: OK (added={0}, skipped={1}, total={2})" -f $added, $skipped, $verified)
}
catch {
    Write-Log ("未处理异常：" + $_.Exception.Message) 'ERROR'
    Write-Output 'RESULT: ERROR'
    exit 2
}
finally {
    if (Test-Path $Script:WorkDir) {
        Remove-Item $Script:WorkDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
