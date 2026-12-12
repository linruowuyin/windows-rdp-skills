<#
.SYNOPSIS
    家庭版 → 专业版版本切换（只切版本，不碰激活）。
.DESCRIPTION
    背景：Windows 家庭版没有远程桌面服务端，也没有 gpedit.msc。升级到专业版后
    才走标准部署流程。本脚本只做一件事——把系统版本从家庭版切到专业版：

      -Check   只读体检：当前版本、是否够条件、该用哪个密钥、现在联不联网。
      -Apply   执行切换（需管理员）：先校验版本和网络，再用 slmgr /ipk 装通用密钥。
      -Verify  重启后复查：版本是否真的切过去了、激活状态如何。

    三条边界，写死在这里：
    1) 不激活、不装任何激活工具、不碰 KMS/MAS。切完是未激活状态，激活由用户
       自己用正版密钥完成。
    2) 只在家庭版（Core*）上执行。专业版以上、企业版、LTSC、Server 一律拒绝——
       从高版本往下切等于降级，而且回不去。
    3) 不自动重启、不自动断网。断网必须人来做：如果你正通过 RDP 连着，
       断网就直接失联，这一条脚本替不了你。

    密钥来源见 references\home-edition.md（来自随包《家升专.pdf》，非微软文档）。
    -Key 可覆盖内置密钥，用于你手上已有正版零售密钥的情况。
.EXAMPLE
    scripts\upgrade_edition.ps1 -Check
    scripts\upgrade_edition.ps1 -Apply
    scripts\upgrade_edition.ps1 -Apply -Key XXXXX-XXXXX-XXXXX-XXXXX-XXXXX
    scripts\upgrade_edition.ps1 -Verify
#>
[CmdletBinding()]
param(
    [switch]$Check,
    [switch]$Apply,
    [switch]$Verify,
    [string]$Key,
    [switch]$Force,
    [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')
# Ensure-Admin 在 _snapshot.ps1 里，不在 _common.ps1；少了这一句，-Apply 走到提权会报"找不到命令"
. (Join-Path $PSScriptRoot '_snapshot.ps1')
$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir "edition_$(Get-Date -Format yyyyMMdd_HHmmss).log"
function Log($m) { Write-SkillLog -Message $m -LogFile $log }

if (-not $Check -and -not $Apply -and -not $Verify) { $Check = $true }

# ---------- 版本与密钥表 ----------
# 3V66T：Win10/11 家庭版 → 专业版 的通用零售密钥，只切版本不激活。
# XWHF9：家庭中文版（CoreCountrySpecific，国内品牌机预装）专用，3V66T 在它上面会失败。
$KeyTable = [ordered]@{
    'Core'                 = @{ Target = 'Professional'; Key = 'VK7JG-NPHTM-C97JM-9MPGT-3V66T'; Note = '家庭版' }
    'CoreN'                = @{ Target = 'Professional'; Key = 'VK7JG-NPHTM-C97JM-9MPGT-3V66T'; Note = '家庭版 N' }
    'CoreSingleLanguage'   = @{ Target = 'Professional'; Key = 'VK7JG-NPHTM-C97JM-9MPGT-3V66T'; Note = '家庭单语言版' }
    'CoreCountrySpecific'  = @{ Target = 'Professional'; Key = 'XWHF9-NJ9MR-7KKR3-PRWGG-WXCKG'; Note = '家庭中文版（国内预装常见）' }
}
# 已经是这些版本就不该动：切过去是降级，而且基本回不来
$HigherEditions = @('Professional', 'ProfessionalN', 'ProfessionalWorkstation', 'ProfessionalEducation',
    'Enterprise', 'EnterpriseN', 'EnterpriseS', 'EnterpriseSN', 'IoTEnterprise', 'IoTEnterpriseS',
    'Education', 'EducationN', 'ServerNT', 'ServerRdsh')

$cv = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
$editionId = [string]$cv.EditionID
$productName = [string]$cv.ProductName
$displayVer = [string]$cv.DisplayVersion
$build = [string]$cv.CurrentBuildNumber

function Get-LicenseInfo {
    try {
        $p = Get-CimInstance SoftwareLicensingProduct -Filter "PartialProductKey IS NOT NULL AND Name LIKE 'Windows%'" -ErrorAction Stop |
            Select-Object -First 1
        if (-not $p) { return $null }
        $names = @{ 0 = '未授权'; 1 = '已激活'; 2 = '宽限期'; 3 = '额外宽限'; 4 = '非正版宽限'; 5 = '通知模式'; 6 = '扩展宽限' }
        return [pscustomobject]@{
            PartialKey    = [string]$p.PartialProductKey
            Status        = [int]$p.LicenseStatus
            StatusText    = $(if ($names.ContainsKey([int]$p.LicenseStatus)) { $names[[int]$p.LicenseStatus] } else { "未知($($p.LicenseStatus))" })
            Description   = [string]$p.Description
            GraceMinutes  = [int]$p.GracePeriodRemaining
        }
    } catch { return $null }
}

# 联网检测：走 TCP 而不是 HTTP——避免代理、DNS 污染、NCSI 页面这些干扰
function Test-Online {
    foreach ($t in @(@('8.8.8.8', 53), @('223.5.5.5', 53))) {
        $c = New-Object System.Net.Sockets.TcpClient
        try {
            if ($c.ConnectAsync($t[0], $t[1]).Wait(900)) { return $true }
        } catch {
        } finally { try { $c.Close() } catch { } }
    }
    return $false
}

$lic = Get-LicenseInfo
$rule = $null
# 用 -eq 逐项比而不是 $KeyTable.Contains()：OrderedDictionary 的 Contains 区分大小写，
# 注册表读出来的值大小写不一定完全一致，宁可放宽这一层也不要在用户机器上判成"未知版本"。
foreach ($k in $KeyTable.Keys) {
    if ($k -eq $editionId) { $rule = $KeyTable[$k]; break }
}
$isHigher = $HigherEditions -contains $editionId
$online = Test-Online
$sessionName = [string]$env:SESSIONNAME
$isRdpSession = $sessionName -match '^(?i)RDP'

Write-Host '===== 系统版本 ====='
Log ("当前版本    : {0}（EditionID={1}）" -f $productName, $editionId)
Log ("版本号      : {0} build {1}" -f $displayVer, $build)
if ($lic) {
    Log ("授权        : {0}，密钥尾号 {1}，渠道 {2}" -f $lic.StatusText, $lic.PartialKey, $lic.Description)
    if ($lic.Status -eq 2) { Log ("              宽限期剩余约 {0} 天" -f [math]::Round($lic.GraceMinutes / 1440, 1)) }
} else {
    Log '授权        : 读取失败（SoftwareLicensingProduct 无匹配项）'
}
Log ("网络        : {0}" -f $(if ($online) { '已联网' } else { '已断网' }))
Log ("当前会话    : {0}{1}" -f $sessionName, $(if ($isRdpSession) { '（远程会话，断网或重启都会直接失联）' } else { '' }))

# ---------- Check ----------
if ($Check) {
    Write-Host ''
    Write-Host '===== 判定 ====='
    if ($rule) {
        Log ("符合升级条件：{0} → {1}" -f $rule.Note, $rule.Target)
        Log ("将使用密钥    : {0}{1}" -f $rule.Key, $(if ($Key) { "（已用 -Key 覆盖为 $Key）" } else { '' }))
        if ($online) {
            Log '当前已联网。联网状态下 slmgr /ipk 切版会失败（提示无法升级或 0xC004F069），必须先断网。'
            Log 'RESULT: NEED_OFFLINE —— 断网后再执行 -Apply。'
        } else {
            Log 'RESULT: READY —— 已断网，可执行 -Apply。'
        }
        if ($isRdpSession) { Log '注意：你正在远程会话里。断网和重启都会断开连接，建议到物理机前操作。' }
    } elseif ($isHigher) {
        Log ("当前是 {0}，版本高于专业版，不需要也不能升级（往低版本切等于降级，且不可逆）。" -f $editionId)
        Log 'RESULT: NOT_APPLICABLE —— 无需升级。'
    } elseif ($editionId -match '^(?i)(Server)') {
        Log '当前是 Server 版本，原生支持多会话，不需要切专业版。'
        Log 'RESULT: NOT_APPLICABLE —— 无需升级。'
    } else {
        Log ("未识别的版本 {0}，没有对应的切版路径。" -f $editionId)
        Log 'RESULT: UNKNOWN_EDITION —— 无法自动处理。'
    }
    Log "日志: $log"
    exit 0
}

# ---------- Verify ----------
if ($Verify) {
    Write-Host ''
    Write-Host '===== 切版结果复查 ====='
    Log ("EditionID   : {0}" -f $editionId)
    if ($lic) { Log ("授权状态    : {0}，密钥尾号 {1}" -f $lic.StatusText, $lic.PartialKey) } else { Log '授权状态    : 读取失败' }
    if ($editionId -match '^(?i)Professional') {
        if ($lic -and $lic.Status -eq 1) {
            Log 'RESULT: VERIFIED —— 已是专业版且已激活，可以按 setup-workflow 配多用户远程桌面。'
        } else {
            Log 'RESULT: NEED_ACTIVATION —— 版本已切到专业版，但尚未激活。用正版密钥在 设置→系统→激活 里激活。'
        }
    } else {
        Log 'RESULT: VERIFY_PENDING —— 版本仍不是专业版。若刚执行过 -Apply，说明还没重启；若已重启，切版没成功，看日志里的 slmgr 输出。'
    }
    Log "日志: $log"
    exit 0
}

# ---------- Apply ----------
Write-Host ''
Write-Host '===== 执行切版 ====='
if (-not $rule) {
    Log ('RESULT: NOT_APPLICABLE —— 当前版本 {0} 不在可升级范围内，拒绝执行。' -f $editionId)
    Log '从高版本往专业版切是降级操作，回不去，脚本不提供这条路。'
    Log "日志: $log"
    exit 5
}

# 前提先查、代价最小的在前：联网时硬跑只会拿到一条看不出原因的失败码，
# 别让人先提权、先确认，到头来才发现得断网。
$online = Test-Online
if ($online) {
    Log 'RESULT: NEED_OFFLINE —— 当前已联网，切版会失败。请断网后重试（物理机操作，RDP 断网会失联）。'
    Log "日志: $log"
    exit 4
}

$useKey = if ($Key) { $Key } else { $rule.Key }
$useKey = $useKey.Trim().ToUpper()   # slmgr 对大小写宽容，但统一成大写省去来回确认
if ($useKey -notmatch '^([A-Z0-9]{5}-){4}[A-Z0-9]{5}$') {
    Log ("RESULT: BAD_KEY —— 密钥格式不对: {0}" -f $useKey)
    Log '正确格式是 5 组、每组 5 位大写字母数字，用减号连接。'
    Log "日志: $log"
    exit 6
}
$expectTail = ($useKey -split '-')[-1]

if ($DryRun) {
    Log ("将把 {0} 切到 {1}" -f $rule.Note, $rule.Target)
    Log ("将装载密钥的尾号为 {0}（完整密钥不打印、不落盘）" -f $expectTail)
    Log '将把切版前状态记录到 logs\edition_backup_<时间戳>\before.json'
    Log '不会激活、不会重启、不会改任何系统文件。'
    Log 'RESULT: DRYRUN —— 前提都满足，去掉 -DryRun 就是真执行。'
    Log "日志: $log"
    exit 0
}

if (-not $Force) {
    $msg = "将把 {0} 切到 {1}，密钥尾号 {2}。`n这条操作不可逆（回家庭版只能重装系统），切完处于未激活状态。`n确认执行？输入 YES" -f $rule.Note, $rule.Target, $expectTail
    $c = Read-Host $msg
    if ($c -ne 'YES') { Log '用户取消，未做改动'; exit 0 }
}

if (-not (Ensure-Admin -ScriptPath $PSCommandPath -BoundParams $PSBoundParameters)) { exit }
Log "管理员权限 OK（$([Security.Principal.WindowsIdentity]::GetCurrent().Name)）"

# 执行前留档：只记版本与密钥尾号，不落完整密钥
$snapDir = Join-Path $logDir ('edition_backup_' + (Get-Date -Format 'yyyyMMdd_HHmmss'))
New-Item -ItemType Directory -Path $snapDir -Force | Out-Null
$beforeJson = [ordered]@{
    at = (Get-Date).ToString('o'); editionId = $editionId; productName = $productName
    currentVersion = [string]$cv.CurrentVersion; build = $build; displayVersion = $displayVer
    licenseStatus = $(if ($lic) { $lic.Status } else { $null })
    partialKey = $(if ($lic) { $lic.PartialKey } else { '' })
} | ConvertTo-Json -Depth 4
Write-Utf8NoBom -Path (Join-Path $snapDir 'before.json') -Content $beforeJson
Log "切版前状态已记录: $snapDir\before.json"

Log "装密钥（尾号 $expectTail）..."

$cscript = Join-Path $env:SystemRoot 'System32\cscript.exe'
$slmgr = Join-Path $env:SystemRoot 'System32\slmgr.vbs'
$r = Invoke-External -FilePath $cscript -Arguments @('//nologo', $slmgr, '/ipk', $useKey)
if ($r.StdOut) { Log ("slmgr: " + ($r.StdOut -replace "`r?`n", ' ')) }
if ($r.StdErr) { Log ("slmgr(stderr): " + ($r.StdErr -replace "`r?`n", ' ')) }

# 判据不看 slmgr 的文字（编码/语言不可靠），看系统自己记的密钥尾号变没变
Start-Sleep -Seconds 2
$after = Get-LicenseInfo
$newEdition = [string](Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion').EditionID
Write-Host ''
Write-Host '===== 结果 ====='
if ($after -and $after.PartialKey -eq $expectTail) {
    Log ("密钥已装上（尾号 {0}），EditionID 当前 {1}" -f $after.PartialKey, $newEdition)
    if ($newEdition -match '^(?i)Professional') {
        Log 'RESULT: EDITION_SWITCHED —— 已是专业版，重启后按 -Verify 复查激活状态。'
    } else {
        Log 'RESULT: NEED_REBOOT —— 密钥已装，版本号要重启后才会变。重启（关机再开，不是快速启动）后再跑 -Verify。'
    }
} else {
    $tailNow = if ($after) { $after.PartialKey } else { '(读不到)' }
    Log ("密钥没装上：期望尾号 {0}，实际 {1}" -f $expectTail, $tailNow)
    Log 'RESULT: SWITCH_FAILED —— 常见原因：没真正断网、密钥与当前版本不匹配、或系统被组织策略托管。看上面 slmgr 输出。'
}
Log "日志: $log"
