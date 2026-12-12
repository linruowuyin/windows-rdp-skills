<#
.SYNOPSIS
    只读共享库：版本识别、部署模式识别、ini 段判定。全部只读，无任何写操作。
.DESCRIPTION
    与主 skill（windows-rdp-multiuser/scripts/_common.ps1）的判定逻辑同源，
    但剥离了代理探测、外部程序调用、提权判定等写侧能力，保证体检过程不改动系统。

    判定口径两条，避免误判：
    1) ini 按 VS_FIXEDFILEINFO 索引（如 10.0.26100.9549），资源串是 9949，混用会误报 not supported；
    2) rdpmulti 与 rdpwrap 的判据不同，先定模式再判症状，不互相套用。
#>

$script:RdpMultiTaskName = 'RdpMultiEnable'
$script:RdpMultiPlanPath = Join-Path $env:ProgramData 'RdpMulti\plan.json'
$script:TermsrvDll       = Join-Path $env:SystemRoot 'System32\termsrv.dll'
$script:TermSvcParamsKey = 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService\Parameters'
$script:TsKey            = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$script:RdpPolicyKey     = 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
$script:RdpWrapIni       = 'C:\Program Files\RDP Wrapper\rdpwrap.ini'

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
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
        Path          = $Path
        BinaryVersion = $bin
        ResourceVersion = $res
        Sha256        = $sha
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
        Installed  = [bool]($task -or $plan)
        TaskExists = [bool]$task
        TaskResult = $taskResult
        PlanExists = [bool]$plan
        PlanBuild  = $(if ($plan) { [string]$plan.build } else { $null })
        PlanStale  = $stale
        Dll        = $dll
    }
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
    return ("由 windows-rdp-checkup {0} 生成 · {1}" -f (Get-SkillVersion), $script:SkillOrigin)
}

# 环境指纹：反馈只带这些，够定位又不含隐私（无用户名/密码/计算机名）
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

# JSON / Markdown 不能带 BOM（`Set-Content -Encoding UTF8` 在 PS 5.1 下必带）。
# 与部署版 _common.ps1 里的同名函数保持一致。
function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Content
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [IO.File]::WriteAllText($Path, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

# 与部署版一致：只说去哪说、说什么有用。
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

