<#
.SYNOPSIS
    Windows 远程桌面只读体检：判定本机能否开多用户远程桌面，缺什么、下一步做什么。
.DESCRIPTION
    零权限、零改动。不注册任务、不改注册表、不启停服务、不写 ProgramData。
    唯一的写操作是把 -Report 的诊断报告存进本 skill 自己的 logs/ 目录。

    症状码与主 skill（windows-rdp-multiuser）的 self_heal.ps1 同源，
    便于体检结果直接对应到修复动作。

    输出语言跟随系统区域：中文系统显示中文，其他显示英文。
.PARAMETER Report
    生成脱敏诊断报告（环境指纹 + 症状指纹），可直接贴到 issue。
.PARAMETER Json
    以 JSON 输出结果，供其他 agent 程序化消费。
.EXAMPLE
    checkup.ps1
    checkup.ps1 -Report
    checkup.ps1 -Json
#>
[CmdletBinding()]
param(
    [switch]$Report,
    [switch]$Json
)

$ErrorActionPreference = 'Continue'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')

$findings = New-Object System.Collections.Generic.List[object]

function Add-Finding {
    param([string]$Code, [string]$Detail, [string]$Level = 'warn', [string]$Fix = '',
          [string]$DetailEn = '', [string]$FixEn = '')
    $findings.Add([pscustomobject]@{
        Code = $Code; Detail = $Detail; Level = $Level; Fix = $Fix
        DetailEn = $DetailEn; FixEn = $FixEn
    })
}
# 取出对应语言的详情/建议
function FDetail($f) { if ($script:SkillLang -eq 'en' -and $f.DetailEn) { $f.DetailEn } else { $f.Detail } }
function FFix($f)    { if ($script:SkillLang -eq 'en' -and $f.FixEn) { $f.FixEn } else { $f.Fix } }

function Say {
    param([string]$Text, [string]$Color = 'Gray')
    if ($Json) { return }
    # 空行输出单个空格：部分宿主/管道会吞掉纯空行，导致标题粘在一起
    if ($Text -eq '') { Write-Host ' ' } else { Write-Host $Text -ForegroundColor $Color }
}

# ---------- 系统 ----------
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
$dll = Get-TermsrvInfo
$mode = Get-RdpMode
$isHome = ($os -and $os.Caption -match '(?i)Home')

Say (T '===== Windows 远程桌面体检（只读，不改动任何设置） =====' '===== Windows Remote Desktop checkup (read-only, changes nothing) =====') 'Cyan'
Say ''
Say (T '[系统]' '[System]') 'White'
if ($os) { Say ("  " + $os.Caption + "   " + $os.Version + " (build " + $os.BuildNumber + ")") }
Say ('  ' + (T '架构 ' 'Arch ') + '       ' + $env:PROCESSOR_ARCHITECTURE)
Say ('  ' + (T '权限 ' 'Rights ') + '      ' + $(if (Test-IsAdmin) { T '管理员' 'administrator' } else { T '普通用户（体检不需要管理员）' 'standard user (checkup needs no admin)' }))
Say ''
Say '[termsrv.dll]' 'White'
if ($dll) {
    Say ('  ' + (T '资源版本 ' 'File version ') + '   ' + $dll.ResourceVersion)
    Say ('  ' + (T '二进制版本 ' 'Binary version ') + ' ' + $dll.BinaryVersion + '   <- ' + (T 'rdpwrap.ini 按这个索引' 'rdpwrap.ini indexes on this'))
    Say ('  SHA256      ' + $dll.Sha256.Substring(0, 16) + '...')
} else {
    Say (T '  未找到 termsrv.dll' '  termsrv.dll not found') 'Red'
    Add-Finding -Code 'DLL_MISSING' -Detail 'System32\termsrv.dll 不存在' -Level 'error' `
        -DetailEn 'System32\termsrv.dll does not exist'
}
Say ('  ' + (T '部署模式 ' 'Mode ') + '    ' + $mode + $(if ($mode -eq 'none') { T '（未部署任何多会话方案）' ' (no multi-session solution deployed)' } else { '' }))
if ($isHome) { Say (T '  版本提示    Windows 家庭版：需额外处理，见 home-edition.md' '  Note        Windows Home: needs extra steps, see home-edition.md') 'Yellow' }

# ---------- 基础三项 ----------
Say ''
Say (T '[基础项]' '[Basics]') 'White'

$deny = (Get-ItemProperty $script:TsKey -Name fDenyTSConnections -ErrorAction SilentlyContinue).fDenyTSConnections
if ($deny -eq 0) {
    Say (T '  远程桌面开关   允许连接 (fDenyTSConnections=0)' '  Remote Desktop  accepts connections (fDenyTSConnections=0)') 'Green'
} elseif ($deny -eq 1) {
    Say (T '  远程桌面开关   拒绝连接 (fDenyTSConnections=1)' '  Remote Desktop  refuses connections (fDenyTSConnections=1)') 'Red'
    Add-Finding -Code 'RDP_DISABLED' -Detail 'fDenyTSConnections=1' -Level 'error' -Fix '把 fDenyTSConnections 改为 0' `
        -FixEn 'Set fDenyTSConnections to 0'
} else {
    Say (T '  远程桌面开关   未设置/读取失败（视为关闭）' '  Remote Desktop  unset or unreadable (treated as disabled)') 'Yellow'
    Add-Finding -Code 'RDP_DISABLED' -Detail 'fDenyTSConnections 未设置' -Level 'error' -Fix '把 fDenyTSConnections 改为 0' `
        -DetailEn 'fDenyTSConnections is not set' -FixEn 'Set fDenyTSConnections to 0'
}

$svc = Get-Service -Name TermService -ErrorAction SilentlyContinue
if (-not $svc) {
    Say (T '  TermService    不存在' '  TermService    missing') 'Red'
    Add-Finding -Code 'SERVICE_MISSING' -Detail 'TermService 不存在' -Level 'error' -Fix '系统组件缺失，需 sfc /scannow' `
        -DetailEn 'TermService service does not exist' -FixEn 'System component missing, run sfc /scannow'
} elseif ($svc.Status -ne 'Running') {
    Say ('  TermService    ' + $svc.Status) 'Red'
    Add-Finding -Code 'SERVICE_STOPPED' -Detail "Status=$($svc.Status)" -Level 'error' -Fix '启动 TermService' `
        -FixEn 'Start TermService'
} else {
    Say ('  TermService    Running' + (T "（启动类型 $($svc.StartType)）" " (start type $($svc.StartType))")) 'Green'
}

$listen = Get-NetTCPConnection -LocalPort 3389 -State Listen -ErrorAction SilentlyContinue
if ($listen) {
    Say (T ("  3389 监听      已监听（" + @($listen).Count + " 项）") ("  Port 3389      listening (" + @($listen).Count + " entries)")) 'Green'
} elseif ($deny -ne 0) {
    # 远程桌面整体是关的，3389 必然不监听。这是 RDP_DISABLED 的结果而不是独立毛病，
    # 单独报一条只会让「还没装」听起来像四个问题。
    Say (T '  3389 监听      未监听（远程桌面整体关闭，属正常）' '  Port 3389      not listening (Remote Desktop is off entirely, expected)') 'DarkGray'
} else {
    Say (T '  3389 监听      未监听' '  Port 3389      not listening') 'Yellow'
    Add-Finding -Code 'PORT_NOT_LISTENING' -Detail '3389 无监听' -Level 'warn' -Fix '服务重启或重放补丁后通常恢复' `
        -DetailEn 'Nothing listening on 3389' -FixEn 'Usually recovers after a TermService restart or re-applying the patch'
}

# ---------- 多会话策略 ----------
Say ''
Say (T '[多会话策略]' '[Session policy]') 'White'
$max = (Get-ItemProperty -Path $script:RdpPolicyKey -Name MaxInstanceCount -ErrorAction SilentlyContinue).MaxInstanceCount
$single = (Get-ItemProperty -Path $script:RdpPolicyKey -Name fSingleSessionPerUser -ErrorAction SilentlyContinue).fSingleSessionPerUser

if ($null -eq $max) {
    # MaxInstanceCount 只在补丁生效后才有意义。没部署时报「未配置」等于拿不存在的前提问问题。
    if ($mode -eq 'none') {
        Say (T '  MaxInstanceCount        未配置（还没部署，属正常）' '  MaxInstanceCount        not set (nothing deployed, expected)') 'DarkGray'
    } else {
        Say (T '  MaxInstanceCount        未配置（用系统默认）' '  MaxInstanceCount        not set (system default)') 'Yellow'
        Add-Finding -Code 'MAX_SESSIONS_LOW' -Detail 'MaxInstanceCount 未配置' -Level 'warn' -Fix '设为 10 等较大值' `
            -DetailEn 'MaxInstanceCount is not set' -FixEn 'Set it to a larger value such as 10'
    }
} elseif ([int]$max -le 1) {
    Say ('  MaxInstanceCount        ' + $max + (T '（限制为单会话）' ' (limited to a single session)')) 'Red'
    Add-Finding -Code 'MAX_SESSIONS_LOW' -Detail "MaxInstanceCount=$max" -Level 'error' -Fix '设为 10 等较大值' `
        -FixEn 'Set it to a larger value such as 10'
} else {
    # 值还在但没部署：这是上一轮部署留下的策略，restore 有意保留（只删 uninstall 才彻底清），
    # 在没打补丁的状态下它不起作用。说清楚，别让人以为「明明未部署却还有上限 10」。
    if ($mode -eq 'none') {
        Say ('  MaxInstanceCount        ' + $max + (T '（上一轮部署留下，没打补丁时不生效）' ' (left over from an earlier deployment, inert without the patch)')) 'DarkGray'
    } else {
        Say ('  MaxInstanceCount        ' + $max) 'Green'
    }
}

if ($null -eq $single) {
    Say (T '  fSingleSessionPerUser   未配置（用系统默认）' '  fSingleSessionPerUser   not set (system default)') 'Yellow'
} elseif ([int]$single -eq 1) {
    Say (T '  fSingleSessionPerUser   1 = 同一账号只能一个会话' '  fSingleSessionPerUser   1 = one session per account') 'Yellow'
    Add-Finding -Code 'SINGLE_SESSION_ON' -Detail 'fSingleSessionPerUser=1' -Level 'warn' -Fix '设为 0 才能同账号多会话' `
        -FixEn 'Set it to 0 to allow multiple sessions for the same account'
} else {
    Say (T '  fSingleSessionPerUser   0 = 允许同账号多会话' '  fSingleSessionPerUser   0 = multiple sessions per account allowed') 'Green'
}

# ---------- 按模式检查 ----------
Say ''
Say (T '[方案状态]' '[Solution state]') 'White'
if ($mode -eq 'rdpmulti') {
    $st = Get-RdpMultiState
    Say (T '  rdpmulti 内存热补丁（不修改磁盘上的系统文件）' '  rdpmulti in-memory patch (no on-disk system files touched)')
    if ($st.TaskExists) {
        $okTask = ($st.TaskResult -eq 0)
        Say ('    ' + (T '开机任务 ' 'Boot task ') + (T '        已注册，上次结果 ' '       registered, last result ') + $st.TaskResult + $(if ($okTask) { T ' (0=成功)' ' (0=success)' } else { T ' (非 0=失败)' ' (non-zero=failure)' })) $(if ($okTask) { 'Green' } else { 'Red' })
        if (-not $okTask -and $null -ne $st.TaskResult) {
            Add-Finding -Code 'TASK_FAILED' -Detail "开机任务上次结果=$($st.TaskResult)" -Level 'error' -Fix '重跑 rdpmulti_boot.ps1 或 deploy_rdpmulti.ps1 -Repair' `
                -DetailEn "Boot task last result = $($st.TaskResult)" -FixEn 'Run rdpmulti_boot.ps1 again, or deploy_rdpmulti.ps1 -Repair'
        }
    } else {
        # 关键：普通用户枚举不到 SYSTEM 身份的任务（注册时任务的安全描述符只给
        # Administrators / SYSTEM）。「看不到」不等于「不存在」，而体检本身是免管理员工具，
        # 不能因为自己看不到就判机器坏了——实测踩过：部署刚成功，这里却报 TASK_MISSING。
        if (-not (Test-IsAdmin)) {
            Say (T '    开机任务        看不到（普通权限无法枚举系统任务，需管理员确认）' '    Boot task       not visible (needs admin to enumerate SYSTEM tasks)') 'DarkGray'
            Add-Finding -Code 'TASK_UNVERIFIED' -Detail '开机任务是否存在需管理员权限才能确认' -Level 'info' `
                -Fix '管理员窗口查：Get-ScheduledTask -TaskName RdpMultiEnable；确认缺失再跑 -Repair' `
                -DetailEn 'Whether the boot task exists can only be confirmed with admin rights' `
                -FixEn 'In an admin window run: Get-ScheduledTask -TaskName RdpMultiEnable; only then run -Repair if missing'
        } else {
            Say (T '    开机任务        缺失 —— 重启后补丁不会自动恢复' '    Boot task       missing; the patch will not come back after a reboot') 'Red'
            Add-Finding -Code 'TASK_MISSING' -Detail "开机任务 $($script:RdpMultiTaskName) 缺失" -Level 'error' -Fix 'deploy_rdpmulti.ps1 -Repair' `
                -DetailEn "Boot task $($script:RdpMultiTaskName) is missing"
        }
    }
    if ($st.PlanExists) {
        Say ('    ' + (T '补丁计划 ' 'Patch plan ') + '        ' + (T '存在（build ' 'present (build ') + $st.PlanBuild + '）')
        if ($st.PlanStale) {
            Say (T '    计划与当前 dll  不匹配 —— dll 已被 Windows 更新替换' '    Plan vs. dll    mismatch; a Windows update replaced the dll') 'Red'
            Add-Finding -Code 'PLAN_STALE' -Detail "计划 build=$($st.PlanBuild)，当前 dll=$($dll.BinaryVersion)" -Level 'error' -Fix 'deploy_rdpmulti.ps1 -Repair 重算偏移' `
                -DetailEn "plan build=$($st.PlanBuild), current dll=$($dll.BinaryVersion)" -FixEn 'deploy_rdpmulti.ps1 -Repair to recompute offsets'
        }
    } else {
        Say (T '    补丁计划        缺失' '    Patch plan      missing') 'Red'
        Add-Finding -Code 'PLAN_MISSING' -Detail "缺少 $($script:RdpMultiPlanPath)" -Level 'error' -Fix 'deploy_rdpmulti.ps1 -Repair' `
            -DetailEn "Missing $($script:RdpMultiPlanPath)" -FixEn 'deploy_rdpmulti.ps1 -Repair'
    }
    # 内存补丁是否真在生效需要读 TermService 进程内存，只读版不带 rdpmulti.exe，不做断言
    Say (T '    内存补丁生效    需管理员 + 部署版才能验证（checkup 不下结论，避免误报）' '    Patch active    needs admin and the deployment skill to verify (checkup does not guess)') 'DarkGray'
    Add-Finding -Code 'PATCH_UNVERIFIED' -Detail '只读版无法验证内存补丁是否生效' -Level 'info' -Fix '用部署版 deploy_rdpmulti.ps1 或 rdp_status.ps1 确认' `
        -DetailEn 'The read-only skill cannot verify whether the in-memory patch is active' `
        -FixEn 'Confirm with deploy_rdpmulti.ps1 or rdp_status.ps1'
}
elseif ($mode -eq 'rdpwrap') {
    $svcDll = (Get-ItemProperty $script:TermSvcParamsKey -Name ServiceDll -ErrorAction SilentlyContinue).ServiceDll
    Say ('  rdpwrap   ServiceDll = ' + $svcDll)
    if (-not $svcDll -or $svcDll -notmatch '(?i)rdpwrap|termwrap') {
        Say (T '    ServiceDll 未指向 wrapper —— 补丁未接管' '    ServiceDll does not point at the wrapper; the patch is not in control') 'Red'
        Add-Finding -Code 'WRAPPER_NOT_ACTIVE' -Detail "ServiceDll=$svcDll" -Level 'error' -Fix '重装 wrapper 或检查杀软是否隔离了 rdpwrap.dll' `
            -FixEn 'Reinstall the wrapper, or check whether antivirus quarantined rdpwrap.dll'
    }
    if (Test-Path $script:RdpWrapIni) {
        $iniText = Get-Content $script:RdpWrapIni -Raw -Encoding UTF8
        $item = Get-Item $script:RdpWrapIni
        Say ('    rdpwrap.ini     ' + (T '存在，最后修改 ' 'present, last modified ') + $item.LastWriteTime.ToString('yyyy-MM-dd'))
        if (Test-IniSection -IniText $iniText -Version $dll.BinaryVersion -RequireOffsets) {
            Say ('    ' + (T 'ini 版本段 ' 'ini section ') + '     [' + $dll.BinaryVersion + '] ' + (T '存在且带偏移' 'present with offsets')) 'Green'
        } else {
            Say ('    ' + (T 'ini 版本段 ' 'ini section ') + '     ' + (T "缺 [$($dll.BinaryVersion)] 的完整段 —— 此 build 未适配" "no complete section for [$($dll.BinaryVersion)]; this build is not covered")) 'Red'
            Add-Finding -Code 'INI_NO_BUILD' -Detail "ini 缺 [$($dll.BinaryVersion)] 的完整段" -Level 'error' -Fix 'resolve_ini.ps1 现场生成偏移' `
                -DetailEn "ini has no complete section for [$($dll.BinaryVersion)]" -FixEn 'Run resolve_ini.ps1 to generate offsets locally'
        }
    } else {
        Say (T '    rdpwrap.ini     缺失' '    rdpwrap.ini     missing') 'Red'
        Add-Finding -Code 'INI_MISSING' -Detail '未找到 rdpwrap.ini' -Level 'error' -Fix '先安装 RDP Wrapper' `
            -DetailEn 'rdpwrap.ini not found' -FixEn 'Install RDP Wrapper first'
    }
}
else {
    Say (T '  未部署：既没有 rdpmulti 开机任务，也没有 RDP Wrapper 接管' '  Not deployed: no rdpmulti boot task and no RDP Wrapper takeover') 'Yellow'
    Say (T '    → 当前只能单会话（一个本机 + 一个远程），多人同时登录会被踢' '    -> single session only right now (one local + one remote); a second user gets kicked') 'Yellow'
    Add-Finding -Code 'NOT_DEPLOYED' -Detail '既无 rdpmulti 任务也无 RDP Wrapper' -Level 'warn' -Fix '安装部署版 windows-rdp-multiuser' `
        -DetailEn 'Neither the rdpmulti task nor RDP Wrapper is present' -FixEn 'Install the windows-rdp-multiuser deployment skill'
}

# ---------- 残留检查 ----------
# 只查「当前能不能用」是不够的：上一轮卸载没清干净的东西会在这里咬人。
# 最典型的是已删除账号留下的用户配置文件——ProfileList 里还挂着，
# 新建同名账号会拿到不同 SID，首次登录只能改建出 "<名字>.<计算机名>" 目录。
Say ''
Say (T '[残留]' '[Leftovers]') 'White'
$residue = 0

$profileKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
Get-ChildItem $profileKey -ErrorAction SilentlyContinue | ForEach-Object {
    $sid = $_.PSChildName
    if ($sid -notmatch '^S-1-5-21-') { return }
    $pp = (Get-ItemProperty $_.PSPath -ErrorAction SilentlyContinue).ProfileImagePath
    if (-not $pp -or $pp -notmatch '^[A-Za-z]:\\Users\\') { return }
    $alive = $true
    try { [void](New-Object System.Security.Principal.SecurityIdentifier($sid)).Translate([System.Security.Principal.NTAccount]) }
    catch { $alive = $false }
    if ($alive) { return }
    $dirThere = $false
    try { $dirThere = Test-Path -LiteralPath $pp -ErrorAction Stop } catch { $dirThere = $true }  # 拒绝访问也说明目录还在
    if (-not $dirThere) { return }
    $leaf = Split-Path $pp -Leaf
    # 已部署时这只是历史遗留，不影响当前使用，报 info；未部署时会踩坑（重建同名账号
    # 拿到新 SID，目录只能改建出 "名字.计算机名"），所以升级为 warn。
    $lvl = if ($mode -eq 'none') { 'warn' } else { 'info' }
    Say ('  ' + (T '已删除账号的配置文件残留：' 'Profile folder of a deleted account: ') + $pp) 'Yellow'
    Add-Finding -Code 'RESIDUE_PROFILE' -Detail ("$leaf（该 SID 已无对应账号）") -Level $lvl `
        -Fix "管理员执行：Get-CimInstance Win32_UserProfile | Where-Object { `$_.LocalPath -like '*\$leaf' } | Remove-CimInstance" `
        -DetailEn "$leaf (no account owns this SID any more)" `
        -FixEn "Run as admin: Get-CimInstance Win32_UserProfile | Where-Object { `$_.LocalPath -like '*\$leaf' } | Remove-CimInstance"
    $script:residue++
}

# 运行时目录：只有在「没部署」的状态下才算残留。已部署时 plan.json 等本来就该在。
if ($mode -eq 'none') {
    $leftover = @()
    foreach ($n in @('plan.json', 'last_deploy.log', 'last_run.json', 'run.json', 'last_run.json.prev')) {
        if (Test-Path (Join-Path $env:ProgramData "RdpMulti\$n")) { $leftover += $n }
    }
    if ($leftover.Count -gt 0) {
        Say ('  ' + (T '上一轮部署的运行时文件还在：' 'Runtime files from an earlier deployment remain: ') + 'C:\ProgramData\RdpMulti (' + ($leftover -join (T '、' ', ')) + ')') 'Yellow'
        Add-Finding -Code 'RESIDUE_RUNTIME' -Detail ("C:\ProgramData\RdpMulti 残留 " + $leftover.Count + " 个文件") -Level 'warn' `
            -Fix '确认不需要回滚后，管理员删除该目录' `
            -DetailEn ("C:\ProgramData\RdpMulti holds " + $leftover.Count + " leftover files") `
            -FixEn 'Delete that directory as admin once you are sure you will not need to roll back'
        $script:residue++
    }
}

if ($script:residue -eq 0) { Say (T '  没有发现上一轮留下的东西。' '  Nothing left over from earlier runs.') 'Green' }

# ---------- 结论 ----------
$errs = @($findings | Where-Object { $_.Level -eq 'error' })
$warns = @($findings | Where-Object { $_.Level -eq 'warn' })
$infos = @($findings | Where-Object { $_.Level -eq 'info' })

# 「还没装」不是「坏了」。单独给一个状态，别让新手看到 BLOCKED 以为机器出故障。
$verdict = if ($mode -eq 'none') { 'NOT_DEPLOYED' }
           elseif ($errs.Count -eq 0 -and $warns.Count -eq 0) { 'HEALTHY' }
           elseif ($errs.Count -eq 0) { 'DEGRADED' }
           else { 'BLOCKED' }

Say ''
Say (T '[结论]' '[Verdict]') 'White'
if ($mode -eq 'none') {
    # 「还没装」不等于「坏了」。这里说清装完能得到什么、下一步做什么，
    # 不要把 RDP_DISABLED 这种内部码当结论丢给用户。
    Say (T '  这台电脑还没装多用户远程桌面。' '  Multi-user Remote Desktop is not set up on this machine.') 'Yellow'
    Say ''
    Say (T '  装好之后：这台电脑上的程序和窗口照常跑，同时你可以从另一台设备' '  Once it is, programs and windows keep running here while you connect')
    Say (T '  连进来用一个独立桌面，两边鼠标键盘互不抢占；多人同时登录也能用。' '  from another device into a separate desktop. Input never fights. Several people can log in at once.')
    Say ''
    if ($deny -ne 0) {
        Say (T '  远程桌面现在是关着的，装的时候会自动打开，不用你手动改设置。' '  Remote Desktop is currently off; the installer turns it on for you.')
    } else {
        Say (T '  远程桌面本身已经开着，装上补丁就能支持多人同时登录。' '  Remote Desktop is already on; the patch is all that is missing for concurrent logins.')
    }
} elseif ($verdict -eq 'HEALTHY') {
    Say (T '  多用户远程桌面可用：基础项与方案状态均正常。' '  Multi-user Remote Desktop works: basics and solution state are both clean.') 'Green'
} elseif ($verdict -eq 'DEGRADED') {
    Say ((T '  能连但不完整：' '  Connects but incomplete: ') + (($warns | ForEach-Object { $_.Code }) -join ', ')) 'Yellow'
} else {
    Say ((T '  当前不可用，阻塞项：' '  Unusable right now, blocked by: ') + (($errs | ForEach-Object { $_.Code }) -join ', ')) 'Red'
}

# 未部署时，RDP_DISABLED / MAX_SESSIONS_LOW 这类是「还没开始」的必然结果，
# 一律不列；只列真正意外的发现（比如残留）。
# PS 5.1 里 `@()` 包裹泛型 List 会抛「参数类型不匹配」，必须显式 ToArray()。
$showList = $findings.ToArray()
if ($mode -eq 'none') {
    $showList = @($findings.ToArray() | Where-Object { $_.Code -notin @('NOT_DEPLOYED', 'RDP_DISABLED', 'PORT_NOT_LISTENING', 'MAX_SESSIONS_LOW') })
}
if ($showList.Count -gt 0) {
    Say ''
    Say (T '[明细]' '[Details]') 'White'
    foreach ($f in $showList) {
        # 英文标签长短不一（[BLOCK] 7 / [WARN] 6 / [INFO] 6），补齐到同宽；中文两字本来就等宽
        $tagRaw = switch ($f.Level) { 'error' { T '[阻塞]' '[BLOCK]' } 'warn' { T '[警告]' '[WARN]' } default { T '[信息]' '[INFO]' } }
        $tag = if ($script:SkillLang -eq 'en') { $tagRaw.PadRight(8) } else { "$tagRaw " }
        Say ('  ' + $tag + $f.Code + ' — ' + (FDetail $f))
        if ($f.Fix) { Say ('          ' + (T '建议: ' 'Fix: ') + (FFix $f)) 'DarkGray' }
    }
}

Say ''
Say (T '[下一步]' '[Next step]') 'White'
if ($mode -eq 'none') {
    Say (T '  说一句「装」就行——部署版会先快照、再改设置，失败了能一键回滚。' '  Just say "install". The deployment skill snapshots first, then changes settings, and can roll back in one step.')
    Say (T '  中途只有一次需要你点「允许」，装完之后所有操作都不用再确认。' '  You click "yes" once during setup; nothing after that needs confirmation.')
} elseif ($verdict -eq 'HEALTHY') {
    Say (T '  无需改动。如需新增远程账号：maintain.ps1 -Action add-user' '  Nothing to do. To add another remote account: maintain.ps1 -Action add-user')
} else {
    Say (T '  powershell -File scripts\deploy_rdpmulti.ps1 -Repair   （重算偏移并重放补丁，需要管理员）' '  powershell -File scripts\deploy_rdpmulti.ps1 -Repair   (recompute offsets and re-apply the patch, admin required)')
    Say (T '  若反复失效：self_heal.ps1 -Report 生成报告贴 issue' '  If it keeps failing: self_heal.ps1 -Report and attach the report to an issue')
}
Say ''
if ($verdict -eq 'NOT_DEPLOYED') {
    if ($showList.Count -gt 0) {
        Say ('RESULT: NOT_DEPLOYED ' + (T '—— ' '— ') + (T "还没装；另有 $($showList.Count) 项发现，见上" "not installed; $($showList.Count) other findings above"))
    } else {
        Say ('RESULT: NOT_DEPLOYED ' + (T '—— ' '— ') + (T '还没装，也没有遗留问题' 'not installed, no leftovers either'))
    }
} else {
    if ($verdict -eq 'HEALTHY' -and $findings.Count -gt 0) {
        Say ('RESULT: HEALTHY ' + (T '—— ' '— ') + (T "可用（$($findings.Count) 条提示，不影响使用）" "usable ($($findings.Count) informational notes)"))
    } else {
        Say ('RESULT: ' + $verdict + (T ' —— ' ' — ') + (T "症状 $($findings.Count) 项（阻塞 $($errs.Count) / 警告 $($warns.Count) / 信息 $($infos.Count)）" "$($findings.Count) findings (block $($errs.Count) / warn $($warns.Count) / info $($infos.Count))"))
    }
}
Say ''
# 卡住的时候最需要出口：给出反馈入口，别让用户走到死路自己猜。
if ($verdict -eq 'BLOCKED' -or $verdict -eq 'DEGRADED') { Show-FeedbackHint -Brief }
Say (Get-ToolSignature) 'DarkGray'

# ---------- JSON ----------
# 两个 PS 5.1 实测坑：
#   1) 哈希表值里写 $(if ...) 会抛 ArgumentException —— 先算成变量；
#   2) [ordered]@{} 的值不能是 List[object]，必须显式转 [object[]]。
if ($Json) {
    $sysText = 'unknown'
    if ($os) { $sysText = "$($os.Caption) $($os.Version) build $($os.BuildNumber)" }
    $dllObj = [ordered]@{ resource = ''; binary = ''; sha256 = '' }
    if ($dll) { $dllObj.resource = $dll.ResourceVersion; $dllObj.binary = $dll.BinaryVersion; $dllObj.sha256 = $dll.Sha256 }
    $findingsArr = [object[]]$findings.ToArray()
    $payload = [ordered]@{
        result   = $verdict
        skill    = (Get-SkillVersion)
        system   = $sysText
        mode     = $mode
        dll      = $dllObj
        findings = $findingsArr
    }
    Write-Output ($payload | ConvertTo-Json -Depth 6)
}

# ---------- 报告 ----------
if ($Report) {
    $fp = Get-EnvFingerprint
    $codes = @($findings | Select-Object -ExpandProperty Code | Sort-Object -Unique)
    $fingerprint = if ($codes.Count -gt 0) { $codes -join '|' } else { 'NONE' }
    $logDir = Join-Path $skillRoot 'logs'
    New-Item -ItemType Directory -Path $logDir -Force | Out-Null
    $out = Join-Path $logDir ("checkup_{0}.md" -f (Get-Date -Format 'yyyyMMdd_HHmmss'))

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine('# ' + (T 'Windows 远程桌面体检报告' 'Windows Remote Desktop checkup report'))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## ' + (T '环境' 'Environment'))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| ' + (T '项' 'Item') + ' | ' + (T '值' 'Value') + ' |')
    [void]$sb.AppendLine('|---|---|')
    [void]$sb.AppendLine('| ' + (T 'skill 版本' 'Skill version') + " | $($fp.SkillVersion) |")
    [void]$sb.AppendLine('| ' + (T '系统' 'OS') + " | $($fp.OS) |")
    [void]$sb.AppendLine('| ' + (T '架构' 'Arch') + " | $($fp.Arch) |")
    [void]$sb.AppendLine('| PowerShell | ' + "$($fp.PowerShell) |")
    [void]$sb.AppendLine('| ' + (T '部署模式' 'Mode') + " | $($mode) |")
    [void]$sb.AppendLine('| ' + (T 'termsrv.dll 资源版本' 'termsrv.dll file version') + " | $($fp.DllResource) |")
    [void]$sb.AppendLine('| ' + (T 'termsrv.dll 二进制版本' 'termsrv.dll binary version') + " | $($fp.DllBinary) |")
    [void]$sb.AppendLine('| termsrv.dll SHA256 | ' + "$($fp.DllSha256) |")
    [void]$sb.AppendLine('| ' + (T '管理员运行' 'Ran as admin') + " | $($fp.IsAdmin) |")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## ' + (T '结论' 'Verdict'))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("``RESULT: $verdict``")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine((T '症状指纹' 'Symptom fingerprint') + ": ``$fingerprint``")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('## ' + (T '明细' 'Details'))
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('| ' + (T '级别' 'Level') + ' | ' + (T '症状码' 'Code') + ' | ' + (T '详情' 'Detail') + ' | ' + (T '建议' 'Fix') + ' |')
    [void]$sb.AppendLine('|---|---|---|---|')
    foreach ($f in $findings) {
        [void]$sb.AppendLine("| $($f.Level) | ``$($f.Code)`` | $(FDetail $f) | $(FFix $f) |")
    }
    if ($findings.Count -eq 0) { [void]$sb.AppendLine('| - | - | ' + (T '无异常' 'no findings') + ' | - |') }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('> ' + (T '本报告由 checkup.ps1 -Report 生成，不含用户名、密码、计算机名。' 'Generated by checkup.ps1 -Report. Contains no user name, password or computer name.'))
    [void]$sb.AppendLine('> ' + (Get-ToolSignature))

    Write-Utf8NoBom -Path $out -Content $sb.ToString()
    Say ''
    Say ((T '报告已保存: ' 'Report saved: ') + $out) 'Cyan'
    Say (T '整份内容可直接贴到项目 issue。' 'The whole file can be pasted into a project issue.') 'Cyan'
}
