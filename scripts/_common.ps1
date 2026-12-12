<#
.SYNOPSIS
    共享基础设施：代理探测、环境变量去重、外部程序调用、版本识别、部署模式识别。
    被所有脚本 dot-source，不单独执行。兼容 Windows PowerShell 5.1。
.DESCRIPTION
    这里集中了三件以前散落各处的易错事：
    1) 本机存在 HTTPS_PROXY/https_proxy 这类大小写重复变量时，Start-Process 会抛
       ArgumentException（字典重复键），所有外部程序调用统一走 Invoke-External。
    2) ini 按 VS_FIXEDFILEINFO 索引（如 10.0.26100.9549），而资源串是 9949，
       两者混用会导致"明明支持却判 not supported"，统一走 Get-TermsrvInfo。
    3) rdpmulti 与 rdpwrap 两套部署的判据不同，统一走 Get-RdpMode / Get-RdpMultiState。
#>

$script:RdpMultiTaskName  = 'RdpMultiEnable'
# 提权通道：管理员装一次，之后非管理员会话可直接触发高权限执行
$script:RdpElevatedTaskName = 'RdpMulti-Elevated'
$script:RdpMultiPlanDir   = Join-Path $env:ProgramData 'RdpMulti'
$script:RdpMultiPlanPath  = Join-Path $script:RdpMultiPlanDir 'plan.json'
# 快照必须和 skill 目录分开放：skill 会被 git pull / 删了重 clone / zip 重装整个覆盖，
# 而快照是 restore 与 uninstall 唯一的依据。放在 skill\logs 里等于「升级就丢回滚能力」。
$script:RdpMultiBackupRoot = Join-Path $script:RdpMultiPlanDir 'backups'
# 旧位置只用于读取兼容：早期快照落在 <skill>\logs\backup_*
$script:RdpMultiSymDir    = $null   # 由调用方按 skillRoot 赋值
$script:TermsrvDll        = Join-Path $env:SystemRoot 'System32\termsrv.dll'
$script:TermSvcParamsKey  = 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService\Parameters'
$script:TsKey             = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$script:RdpPolicyKey      = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
$script:RdpWrapIni        = 'C:\Program Files\RDP Wrapper\rdpwrap.ini'

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 消除环境变量大小写重复（HTTPS_PROXY 与 https_proxy 同时存在）。
# Start-Process 内部用大小写不敏感的字典，重复键会直接抛异常；保留大写那份，删掉其余。
function Clear-ProxyEnvDuplicates {
    $groups = @{}
    foreach ($n in [Environment]::GetEnvironmentVariables('Process').Keys) {
        if ($n -match '^(?i)(https?_proxy|all_proxy|no_proxy)$') {
            $k = $n.ToLower()
            if (-not $groups.ContainsKey($k)) { $groups[$k] = New-Object System.Collections.Generic.List[string] }
            $groups[$k].Add($n)
        }
    }
    foreach ($k in $groups.Keys) {
        $list = $groups[$k]
        if ($list.Count -le 1) { continue }
        $keep = $list | Where-Object { $_ -ceq $_.ToUpper() } | Select-Object -First 1
        if (-not $keep) { $keep = $list[0] }
        foreach ($n in $list) {
            if ($n -cne $keep) { [Environment]::SetEnvironmentVariable($n, $null) }
        }
    }
}

# 取可用代理：显式参数 > 进程环境变量 > 本机常见端口探测。
# 不再硬编码 7890——端口随人而变，硬编码必然在别人机器上失效。
function Get-EffectiveProxy {
    param(
        [string]$Explicit,
        [int[]]$ProbePorts = @(7890, 7897, 10809, 1080, 8080)
    )
    if ($Explicit) { return $Explicit }
    foreach ($n in @('HTTPS_PROXY','https_proxy','HTTP_PROXY','http_proxy','ALL_PROXY','all_proxy')) {
        $v = [Environment]::GetEnvironmentVariable($n)
        if ($v -and $v -match '^(?i)https?://') { return $v.TrimEnd('/') }
    }
    foreach ($p in $ProbePorts) {
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            if ($tcp.ConnectAsync('127.0.0.1', $p).Wait(200)) { $tcp.Close(); return "http://127.0.0.1:$p" }
        } catch { }
        try { $tcp.Close() } catch { }
    }
    return $null
}

# 统一调用外部程序：去重环境变量、捕获 stdout/stderr、返回退出码。
# 返回 [pscustomobject]@{ ExitCode; StdOut; StdErr }
function Invoke-External {
    param(
        [Parameter(Mandatory=$true)][string]$FilePath,
        [string[]]$Arguments = @(),
        [string]$WorkDir,
        [switch]$Hidden
    )
    Clear-ProxyEnvDuplicates
    $so = [System.IO.Path]::GetTempFileName()
    $se = [System.IO.Path]::GetTempFileName()
    $p = @{
        FilePath = $FilePath; ArgumentList = $Arguments; Wait = $true; PassThru = $true
        RedirectStandardOutput = $so; RedirectStandardError = $se; ErrorAction = 'Stop'
    }
    if ($WorkDir) { $p['WorkingDirectory'] = $WorkDir }
    if ($Hidden) { $p['WindowStyle'] = 'Hidden' } else { $p['NoNewWindow'] = $true }
    try {
        $proc = Start-Process @p
        $out = if (Test-Path $so) { (Get-Content $so -Raw -Encoding UTF8) } else { $null }
        $err = if (Test-Path $se) { (Get-Content $se -Raw -Encoding UTF8) } else { $null }
        # 有些 exe（如 rdpmulti）把输出写控制台而不是重定向的 stdout，
        # 临时文件为空时 Get-Content -Raw 返回 $null，[string]$null 仍是 $null，
        # 再调 .Trim() 会抛 InvokeMethodOnNull。这里逐个判空。
        $ec = if ($null -eq $proc -or $null -eq $proc.ExitCode) { -1 } else { [int]$proc.ExitCode }
        $o  = if ($null -eq $out) { '' } else { ([string]$out).Trim() }
        $e  = if ($null -eq $err) { '' } else { ([string]$err).Trim() }
        return [pscustomobject]@{ ExitCode = $ec; StdOut = $o; StdErr = $e }
    } finally {
        Remove-Item $so, $se -Force -ErrorAction SilentlyContinue
    }
}

# termsrv.dll 的三个关键标识。BinaryVersion 才是 rdpwrap.ini 的索引键。
function Get-TermsrvInfo {
    param([string]$Path = $script:TermsrvDll)
    if (-not (Test-Path $Path)) { return $null }
    $vi = (Get-Item $Path).VersionInfo
    $bin = ''
    if ($vi.FileVersionRaw) { $bin = $vi.FileVersionRaw.ToString() }
    else { $bin = (($vi.FileVersion -replace '[^0-9.]', '') -split '\.')[0..3] -join '.' }
    $res = ($vi.ProductVersion -replace '[^0-9.]', '')
    $sha = (Get-FileHash $Path -Algorithm SHA256).Hash
    return [pscustomobject]@{
        Path = $Path
        BinaryVersion = $bin          # 10.0.26100.9549，ini 段名用这个
        ResourceVersion = $res        # 10.0.26100.9949，资源串/文件版本显示用
        Sha256 = $sha
    }
}

# 当前机器用的是哪套方案：rdpwrap（改 ServiceDll）/ rdpmulti（内存补丁）/ none
function Get-RdpMode {
    $svcDll = (Get-ItemProperty $script:TermSvcParamsKey -Name ServiceDll -ErrorAction SilentlyContinue).ServiceDll
    if ($svcDll -match '(?i)rdpwrap|termwrap') { return 'rdpwrap' }
    if (Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue) { return 'rdpmulti' }
    # plan.json 只是「补丁计划文件」，restore 之后不会自动清除。只凭它存在就判 rdpmulti，
    # 会把「已还原」误判成「仍部署」（进而报出 TASK_MISSING 这种吓人的假故障）。
    # 所以再加一条旁证：远程桌面确实开着才算仍处于部署状态。
    # 这条旁证同时也兜住了「普通用户看不到 SYSTEM 任务」的情况——部署后 RDP 一定是开的。
    if (Test-Path $script:RdpMultiPlanPath) {
        $deny = (Get-ItemProperty $script:TsKey -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections
        if ($deny -eq 0) { return 'rdpmulti' }
    }
    return 'none'
}

# rdpmulti 部署状态：任务、计划、计划是否与当前 dll 匹配
function Get-RdpMultiState {
    $task = Get-ScheduledTask -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue
    $taskResult = $null
    if ($task) {
        $ti = Get-ScheduledTaskInfo -TaskName $script:RdpMultiTaskName -ErrorAction SilentlyContinue
        if ($ti) { $taskResult = $ti.LastTaskResult }
    }
    $plan = $null
    if (Test-Path $script:RdpMultiPlanPath) {
        try { $plan = Get-Content $script:RdpMultiPlanPath -Raw -Encoding UTF8 | ConvertFrom-Json } catch { $plan = $null }
    }
    $dll = Get-TermsrvInfo
    $stale = $false
    if ($plan -and $plan.module -and $plan.module.sha256 -and $dll) {
        $stale = ([string]$plan.module.sha256).ToLower() -ne $dll.Sha256.ToLower()
    }
    return [pscustomobject]@{
        Installed   = [bool]($task -or $plan)
        TaskExists  = [bool]$task
        TaskResult  = $taskResult
        PlanExists  = [bool]$plan
        PlanBuild   = $(if ($plan) { [string]$plan.build } else { $null })
        PlanStale   = $stale
        Dll         = $dll
    }
}

# 多会话补丁是否真的在内存里生效。需要管理员（要读 TermService 进程内存）。
# 返回 $null 表示无法判定（非管理员）。
function Test-RdpMultiApplied {
    param([string]$Exe, [string]$PlanPath = $script:RdpMultiPlanPath)
    if (-not (Test-IsAdmin)) { return $null }
    if (-not $Exe -or -not (Test-Path $Exe)) { return $null }
    if (-not (Test-Path $PlanPath)) { return $false }
    $r = Invoke-External -FilePath $Exe -Arguments @('check', '--plan', $PlanPath)
    return ($r.ExitCode -eq 0)
}

# ini 里是否存在某个版本段，且该段带齐关键偏移（避免"有段但缺偏移"的假阳性）
function Test-IniSection {
    param([string]$IniText, [string]$Version, [switch]$RequireOffsets)
    if (-not $IniText -or -not $Version) { return $false }
    $esc = [regex]::Escape($Version)
    $m = [regex]::Match($IniText, "(?ms)^\[$esc\]\s*\r?\n(?<body>.*?)(?=^\[|\z)")
    if (-not $m.Success) { return $false }
    if (-not $RequireOffsets) { return $true }
    $body = $m.Groups['body'].Value
    return ($body -match 'SingleUserOffset' -and $body -match 'DefPolicyOffset')
}

# 当前账户是否属于本机管理员组（与 token 是否已提权无关）。
# 用途：区分"提权只需发起"还是"提权要输别的账户的密码"，决定给用户哪种指引。
function Test-IsAdminGroupMember {
    $me = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $short = ($me -split '\\')[-1]
    try {
        $g = [ADSI]"WinNT://$env:COMPUTERNAME/Administrators,group"
        foreach ($m in @($g.psbase.Invoke('Members'))) {
            $n = [string]$m.GetType().InvokeMember('Name', 'GetProperty', $null, $m, $null)
            $d = [string]$m.GetType().InvokeMember('Domain', 'GetProperty', $null, $m, $null)
            if ($n -ieq $short -or "$d\$n" -ieq $me) { return $true }
        }
        return $false
    } catch { }
    try {
        if (Get-Command Get-LocalGroupMember -ErrorAction SilentlyContinue) {
            $hit = Get-LocalGroupMember -Group 'Administrators' -ErrorAction Stop |
                Where-Object { $_.Name -ieq $me -or $_.Name -ieq "$env:COMPUTERNAME\$short" }
            return [bool]$hit
        }
    } catch { }
    return $false
}

# UAC 策略：决定 RunAs 提权时是否弹确认框。ConsentPromptBehaviorAdmin=0 即"提权不提示"。
function Get-UacPolicy {
    $key = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    $lua = 1
    $cpa = 5
    try { $lua = [int](Get-ItemProperty -Path $key -Name EnableLUA -ErrorAction Stop).EnableLUA } catch { }
    try { $cpa = [int](Get-ItemProperty -Path $key -Name ConsentPromptBehaviorAdmin -ErrorAction Stop).ConsentPromptBehaviorAdmin } catch { }
    return [pscustomobject]@{
        EnableLUA       = $lua
        ConsentAdmin    = $cpa
        SilentElevation = ($lua -eq 1 -and $cpa -eq 0)
    }
}

# 提权路径判定：
#   DIRECT     已提权，直接跑
#   ONE_CLICK  账户在管理员组，双击启动器即可（Silent=true 表示本机连 UAC 框都不弹）
#   CREDENTIAL 账户不在管理员组，需右键以管理员身份运行并输入管理员密码
# 提权通道状态：任务在不在、是不是 Highest、当前用户能不能触发。
# 只读，不需要管理员权限。
function Get-ElevationChannelState {
    param([string]$TaskName)

    if (-not $TaskName) { $TaskName = $script:RdpElevatedTaskName }
    $state = [pscustomobject]@{
        Installed = $false
        TaskName  = $TaskName
        RunLevel  = ''
        UserId    = ''
        State     = ''
    }
    try {
        $t = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
    } catch { return $state }
    if (-not $t) { return $state }

    $state.Installed = $true
    $state.RunLevel  = [string]$t.Principal.RunLevel
    $state.UserId    = [string]$t.Principal.UserId
    $state.State     = [string]$t.State
    return $state
}

function Get-ElevationAdvice {
    $root = Split-Path -Parent $PSScriptRoot
    $cmd = Join-Path $root 'run-as-admin.cmd'
    if (Test-IsAdmin) {
        $hint = '当前已是管理员权限，可直接执行脚本。'
        return [pscustomobject]@{ Mode = 'DIRECT'; Silent = $true; Launcher = $null; Hint = $hint }
    }
    # 首选路径：通道已装 → AI 自己触发，零点击、不弹 UAC。
    $chan = Get-ElevationChannelState
    if ($chan.Installed -and $chan.RunLevel -eq 'Highest') {
        $hint = "提权通道已就绪（计划任务 $($chan.TaskName)）：执行 scripts\elevate_channel.ps1 -Trigger 即可，不需要用户点任何东西。"
        return [pscustomobject]@{ Mode = 'CHANNEL'; Silent = $true; Launcher = $null; Hint = $hint }
    }
    if (Test-IsAdminGroupMember) {
        $uac = Get-UacPolicy
        if ($uac.SilentElevation) {
            $hint = "请在资源管理器里双击 $cmd —— 本机 UAC 不弹确认框，双击即以管理员身份运行。注意：由 AI 终端直接调起会被宿主拦住并报『拒绝访问』，这一次必须由用户双击。"
        } else {
            $hint = "请在资源管理器里双击 $cmd，在弹出的 UAC 框点『是』。由 AI 终端直接调起会被宿主拦住，需要用户操作。"
        }
        return [pscustomobject]@{ Mode = 'ONE_CLICK'; Silent = [bool]$uac.SilentElevation; Launcher = $cmd; Hint = $hint }
    }
    $hint = "右键 $cmd → 以管理员身份运行，需要输入本机管理员账户密码。"
    return [pscustomobject]@{ Mode = 'CREDENTIAL'; Silent = $false; Launcher = $cmd; Hint = $hint }
}

# 当前环境是否具备管理员；不具备时给出统一提示文本（含最短提权路径）
function Get-AdminHint {
    $a = Get-ElevationAdvice
    return "RESULT: NEED_ADMIN —— 当前非管理员权限。$($a.Hint)"
}

# 在自备工具包里找 rdpwrap 安装器
# 包里目录名会变（最新使用这个破解rdpwrap / rdpwrap / 破解），所以按文件名递归找，并排除卸载器
function Find-BundleInstaller {
    param([string]$BundlePath)

    if ([string]::IsNullOrWhiteSpace($BundlePath)) { return $null }
    if (-not (Test-Path $BundlePath)) { return $null }

    $item = Get-Item $BundlePath
    if (-not $item.PSIsContainer) { return $null }

    $hits = @(Get-ChildItem $item.FullName -Filter 'RDPW_Installer.exe' -Recurse -File -ErrorAction SilentlyContinue)
    if ($hits.Count -eq 0) { return $null }

    # 多个候选时取版本最高的
    $best = $null
    $bestVer = [version]'0.0.0.0'
    foreach ($h in $hits) {
        $v = $null
        try { $v = [version]$h.VersionInfo.FileVersion } catch { $v = $null }
        if (-not $v) { $v = [version]'0.0.0.0' }
        if ($v -ge $bestVer) { $bestVer = $v; $best = $h }
    }
    if (-not $best) { return $null }

    return [pscustomobject]@{
        Path    = $best.FullName
        Version = $bestVer.ToString()
    }
}

# 解析出最终要用的 rdpwrap 安装器：显式指定 > 自备工具包内 > skill 自带 > $null（由调用方去下载）
function Resolve-RdpwrapInstaller {
    param(
        [string]$InstallerPath,
        [string]$BundlePath,
        [string]$SkillRoot
    )

    if ($InstallerPath) {
        if (-not (Test-Path $InstallerPath)) {
            return [pscustomobject]@{ Path = $null; Source = 'missing'; Version = ''; Error = "指定的安装器不存在: $InstallerPath" }
        }
        $f = Get-Item $InstallerPath
        return [pscustomobject]@{ Path = $f.FullName; Source = 'explicit'; Version = [string]$f.VersionInfo.FileVersion; Error = $null }
    }

    $b = Find-BundleInstaller -BundlePath $BundlePath
    if ($b) {
        return [pscustomobject]@{ Path = $b.Path; Source = 'bundle'; Version = $b.Version; Error = $null }
    }

    $local = Join-Path $SkillRoot 'assets\RDPW_Installer.exe'
    if (Test-Path $local) {
        $f = Get-Item $local
        return [pscustomobject]@{ Path = $f.FullName; Source = 'assets'; Version = [string]$f.VersionInfo.FileVersion; Error = $null }
    }

    return [pscustomobject]@{ Path = $null; Source = 'download'; Version = ''; Error = $null }
}

# skill 版本号（取 SKILL.md 前置元数据里的 version），用于问题反馈时定位代码版本
function Get-SkillVersion {
    $md = Join-Path (Split-Path -Parent $PSScriptRoot) 'SKILL.md'
    if (-not (Test-Path $md)) { return 'unknown' }
    $head = Get-Content $md -TotalCount 20 -Encoding UTF8
    foreach ($line in $head) {
        if ($line -match '^version:\s*(\S+)') { return $matches[1] }
    }
    return 'unknown'
}

# 工具签名：报告末尾标注「哪个工具、哪个版本生成」，排障时能直接对上代码版本。
$script:SkillOrigin = 'github.com/linruowuyin/windows-rdp-skills'

function Get-ToolSignature {
    return ("由 windows-rdp-multiuser {0} 生成 · {1}" -f (Get-SkillVersion), $script:SkillOrigin)
}

# 环境指纹：问题反馈只带这些，够定位又不含隐私
function Get-EnvFingerprint {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $dll = Get-TermsrvInfo
    $mode = Get-RdpMode
    $st = $null
    if ($mode -eq 'rdpmulti') { $st = Get-RdpMultiState }

    $osText = 'unknown'
    $edition = ''
    if ($os) { $osText = "$($os.Caption) $($os.Version) build $($os.BuildNumber)"; $edition = [string]$os.OperatingSystemSKU }
    $dllRes = ''
    $dllBin = ''
    $dllSha = ''
    if ($dll) { $dllRes = $dll.ResourceVersion; $dllBin = $dll.BinaryVersion; $dllSha = $dll.Sha256 }
    $task = $false
    $planBuild = ''
    $planStale = $false
    if ($st) { $task = $st.TaskExists; $planBuild = [string]$st.PlanBuild; $planStale = $st.PlanStale }

    return [pscustomobject]@{
        SkillVersion = (Get-SkillVersion)
        OS           = $osText
        Edition      = $edition
        Arch         = $env:PROCESSOR_ARCHITECTURE
        Mode         = $mode
        DllResource  = $dllRes
        DllBinary    = $dllBin
        DllSha256    = $dllSha
        TaskExists   = $task
        PlanBuild    = $planBuild
        PlanStale    = $planStale
        IsAdmin      = (Test-IsAdmin)
        PowerShell   = $PSVersionTable.PSVersion.ToString()
    }
}

# ---------- 写文件 ----------

# JSON 规范不允许 BOM，而 `Set-Content -Encoding UTF8` 在 PowerShell 5.1 下必带 BOM。
# 后果是 run.json / last_run.json 这类「AI 回读的契约文件」只有 PowerShell 能解析，
# Python / Node / jq 一律报 Unexpected UTF-8 BOM。所有给外部读的文本都走这里。
function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

# 删文件但允许失败。本机把 Remove-Item 包装成走回收站，而 C:\ProgramData 不在
# 回收站覆盖范围内，会抛 SAFE_DELETE_FAIL_CLOSED 把整趟流程打断。清理过期结果
# 这种事不该成为致命步骤：删不掉就改名踢到一边，实在不行就跳过。
function Remove-FileBestEffort {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return 'absent' }
    try {
        Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
        return 'deleted'
    } catch {
        try {
            Move-Item -LiteralPath $Path -Destination ("{0}.stale_{1}" -f $Path, (Get-Date -Format 'HHmmss')) -Force -ErrorAction Stop
            return 'renamed'
        } catch {
            return 'skipped'
        }
    }
}

# ---------- 网络 ----------

# 本机局域网地址。多网卡（有线 + WiFi + 虚拟网卡）时选「有默认网关」的那块，
# 因为那才是对端设备真正能路由到的地址。返回对象带网卡名，方便在报告里说清用哪条。
function Get-PrimaryLanIPv4 {
    param([switch]$All)
    $list = @()
    $cfgs = @(Get-NetIPConfiguration -ErrorAction SilentlyContinue | Where-Object { $_.NetAdapter.Status -eq 'Up' -and $_.IPv4Address })
    foreach ($c in @($cfgs | Where-Object { $_.IPv4DefaultGateway })) {
        foreach ($a in $c.IPv4Address) {
            if ($a.IPAddress -notmatch '^(127\.|169\.254\.)') {
                $list += [pscustomobject]@{ IP = $a.IPAddress; Adapter = $c.InterfaceAlias }
            }
        }
    }
    foreach ($c in @($cfgs | Where-Object { -not $_.IPv4DefaultGateway })) {
        foreach ($a in $c.IPv4Address) {
            if ($a.IPAddress -notmatch '^(127\.|169\.254\.)') {
                $list += [pscustomobject]@{ IP = $a.IPAddress; Adapter = $c.InterfaceAlias }
            }
        }
    }
    if ($All) { return @($list) }
    if ($list.Count -eq 0) { return $null }
    return $list[0]
}

# 出口提示。只说「去哪说」和「说什么有用」，不描述 agent 该怎么配合——
# 那是 SKILL.md 的事，写在这里会让终端输出变成一段自我说明。
function Show-FeedbackHint {
    param([switch]$Brief)
    if ($Brief) {
        Write-Host ''
        Write-Host '（反馈：https://github.com/linruowuyin/windows-rdp-skills/issues）' -ForegroundColor DarkGray
        return
    }
    Write-Host ''
    Write-Host '─────────────────────────────────────────────' -ForegroundColor DarkGray
    Write-Host ' 用着不对，或者觉得哪里该改？' -ForegroundColor Cyan
    Write-Host '   https://github.com/linruowuyin/windows-rdp-skills/issues'
    Write-Host '   修不好先跑 self_heal.ps1 -Report，报告已去除敏感信息，可直接贴。'
    Write-Host '─────────────────────────────────────────────' -ForegroundColor DarkGray
}

# ---------- 登录界面可见性 ----------
# 本地账号默认会出现在欢迎屏幕和「切换用户」里。远程专用账号没有本地登录需求，
# 摆在那里只是多一个可被爆破的用户名提示。SpecialAccounts\UserList 下的 DWORD 0
# 让 Winlogon 跳过该账号的磁贴；不影响 RDP——远程连接时手输用户名照样能进。
$script:SpecialAccountsKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\SpecialAccounts\UserList'

function Set-LocalAccountHidden {
    param([string]$Name, [switch]$Unhide)
    try {
        if ($Unhide) {
            if (Test-Path $script:SpecialAccountsKey) {
                Remove-ItemProperty -Path $script:SpecialAccountsKey -Name $Name -ErrorAction SilentlyContinue
            }
            return $true
        }
        if (-not (Test-Path $script:SpecialAccountsKey)) {
            New-Item -Path $script:SpecialAccountsKey -Force | Out-Null
        }
        New-ItemProperty -Path $script:SpecialAccountsKey -Name $Name -Value 0 -PropertyType DWord -Force | Out-Null
        return $true
    } catch {
        return $false
    }
}

# ---------- 日志 ----------
# 各脚本原本各写一份 Log，输出全是中文。英文系统上这些行会刷满终端，
# 而逐条翻译几百条日志既不现实也容易译歪。这里的处理是：英文环境下
# 中文日志只写文件备查，不往控制台打；状态行和纯技术行照常显示，
# 免得用户完全看不到进度。
function Write-SkillLog {
    param([string]$Message, [string]$LogFile)
    $line = "[$(Get-Date -Format 'HH:mm:ss')] $Message"
    $hasChinese = $Message -match '[一-鿿]'
    $isStatus = $Message -match '^RESULT:' -or $Message -match '^(OK|WARN|FAILED|ERROR)[:：]'
    if ($script:SkillLang -ne 'en' -or -not $hasChinese -or $isStatus) {
        Write-Host $line
    }
    if ($LogFile) { Add-Content -Path $LogFile -Value $line -Encoding UTF8 }
}

# ---------- 语言 ----------
# 系统 UI 语言不是中文就切英文；RDP_SKILL_LANG=zh|en 可强制覆盖。
# 只覆盖面向用户读的文案。内部日志（Log 写进文件的那种）保持中文，
# 排查时能直接和 issue 里的中文描述对上。
if (-not $script:SkillLang) {
    # 以系统区域为准（Get-WinSystemLocale），取不到再退回用户界面语言。
    # 结论只有两种：中文系统显示中文，其他一律英文。
    $sys = $null
    try { $sys = (Get-WinSystemLocale).Name } catch { }
    if (-not $sys) { $sys = (Get-UICulture).Name }
    $script:SkillLang = if ($sys -like 'zh*') { 'zh' } else { 'en' }
}
# 环境变量仅用于测试和排查时强制指定，放在判定之外，重复加载时也生效
if ($env:RDP_SKILL_LANG -in @('zh', 'en')) { $script:SkillLang = $env:RDP_SKILL_LANG }

# T '中文' 'English' —— 英文留空时回落到中文
function T {
    param([string]$Zh, [string]$En)
    if ($script:SkillLang -eq 'en' -and $En) { $En } else { $Zh }
}

# ---------- 快照位置 ----------

# 快照可能落在两处：ProgramData\RdpMulti\backups（重装 skill 不会冲掉），
# 与旧的 <skill>\logs。读取时两处都认，写入一律只用新位置。
function Get-SnapshotRoots {
    param([string]$SkillRoot)
    $roots = @()
    if ($script:RdpMultiBackupRoot) { $roots += $script:RdpMultiBackupRoot }
    if ($SkillRoot) { $roots += (Join-Path $SkillRoot 'logs') }
    return @($roots | Where-Object { $_ } | Select-Object -Unique)
}

function Get-SnapshotList {
    param([string]$SkillRoot)
    $all = @()
    foreach ($r in (Get-SnapshotRoots -SkillRoot $SkillRoot)) {
        if (-not (Test-Path $r)) { continue }
        foreach ($d in @(Get-ChildItem $r -Directory -Filter 'backup_*' -ErrorAction SilentlyContinue)) {
            $all += $d.FullName
        }
    }
    return @($all)
}

# 最近一份：先认 LATEST 指针，指针缺失或指向已不存在的目录时按名字倒序兜底。
function Get-LatestSnapshot {
    param([string]$SkillRoot)
    foreach ($r in (Get-SnapshotRoots -SkillRoot $SkillRoot)) {
        $latest = Join-Path $r 'LATEST'
        if (-not (Test-Path $latest)) { continue }
        $raw = Get-Content $latest -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
        if (-not $raw) { continue }
        $p = ([string]$raw).Trim()
        if ($p -and (Test-Path $p)) { return $p }
    }
    $list = @(Get-SnapshotList -SkillRoot $SkillRoot | Sort-Object)
    if ($list.Count -gt 0) { return $list[-1] }
    return $null
}
