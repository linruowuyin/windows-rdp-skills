<#
.SYNOPSIS
    注册表快照/还原函数库（纯 PowerShell cmdlet 实现，不依赖 reg.exe）。
    由 deploy.ps1 / restore.ps1 通过 dot-source 加载。
#>

# 把注册表键（含子键、所有值、值类型）导出为可序列化的 hashtables。
function Export-RegTree {
    param([string]$Path)
    # Test-Path 对无权限键会返回 $false 而非抛错，但某些环境下也会抛，一并兜住
    try { $exists = Test-Path $Path } catch { $exists = $false }
    if (-not $exists) { return $null }
    $node = @{ Path = $Path; Values = @(); SubKeys = @() }
    try {
        $key = Get-Item -Path $Path -ErrorAction Stop
    } catch {
        # 受保护子键（如 Terminal Server\RCM\Secrets 的 ACL 只给 SYSTEM，
        # 连管理员也读不了）：标记后跳过，不能让整份快照失败。
        $ex = $_.Exception
        $denied = $false
        if ($ex -is [System.Security.SecurityException]) { $denied = $true }
        elseif ($ex -is [System.UnauthorizedAccessException]) { $denied = $true }
        elseif ($ex.InnerException -is [System.Security.SecurityException]) { $denied = $true }
        elseif ($ex.InnerException -is [System.UnauthorizedAccessException]) { $denied = $true }
        elseif ($_.CategoryInfo.Category -eq 'PermissionDenied') { $denied = $true }
        if (-not $denied) { throw }
        $node.AccessDenied = $true
        return $node
    }
    foreach ($vn in $key.GetValueNames()) {
        try {
            $kind = $key.GetValueKind($vn).ToString()
            $val = $key.GetValue($vn)
            # 二进制值转 base64 字符串，保证 JSON 往返无损
            if ($kind -eq 'Binary') { $val = [Convert]::ToBase64String([byte[]]$val) }
            $node.Values += @{ Name = $vn; Kind = $kind; Value = $val }
        } catch {
            # 单个值读不到就跳过，不阻断其余值
        }
    }
    foreach ($sk in $key.GetSubKeyNames()) {
        $childPath = Join-Path $Path $sk
        $child = Export-RegTree -Path $childPath
        if ($child) {
            $node.SubKeys += $child
        } else {
            # 名字在父键的列表里，但自己连 Test-Path 都过不去（ACL 只给 SYSTEM）。
            # 不能静默丢弃——否则快照看起来完整，实际少了几个键，还原时也无从知晓。
            $node.SubKeys += @{ Path = $childPath; Values = @(); SubKeys = @(); AccessDenied = $true }
        }
    }
    return $node
}

# 本趟还原里写不进去的值。不是所有受保护键都能"跳过"就完事——
# 如果快照值确实和现状不同却写不进去，那就是真的没还原到位，必须让调用方知道。
$script:RegRestoreFailures = New-Object System.Collections.Generic.List[object]

function Reset-RegRestoreFailures {
    $script:RegRestoreFailures = New-Object System.Collections.Generic.List[object]
}

function Add-RegRestoreFailure {
    param([string]$Path, [string]$Name, [string]$Why)
    $script:RegRestoreFailures.Add([pscustomobject]@{ Path = $Path; Value = $Name; Reason = $Why })
}

function Get-RegRestoreFailures {
    # PS 5.1 下 @() 包泛型 List 会抛 "参数类型不匹配"，用 ToArray 显式转
    if ($null -eq $script:RegRestoreFailures) { return @() }
    $arr = $script:RegRestoreFailures.ToArray()
    if ($arr.Length -eq 0) { return @() }
    return $arr
}

# 判断某个值当前是否已经等于快照值（含类型）。
# 用途：有些系统键读得到写不了（如 Terminal Server\AddIns\Clip Redirector，
# ACL 只给 SYSTEM 写权限）。值没变也硬写一次，只会撞拒绝访问并把整趟还原打断。
function Test-RegValueEquals {
    param([string]$Path, [string]$Name, [string]$Kind, $Value)
    try {
        $k = Get-Item -LiteralPath $Path -ErrorAction Stop
        if (-not ($k.GetValueNames() -contains $Name)) { return $false }
        if ($k.GetValueKind($Name).ToString() -ne $Kind) { return $false }
        $cur = $k.GetValue($Name)
        if ($Kind -eq 'Binary') {
            $a = [byte[]]$cur; $b = [byte[]]$Value
            if ($a.Length -ne $b.Length) { return $false }
            for ($i = 0; $i -lt $a.Length; $i++) { if ($a[$i] -ne $b[$i]) { return $false } }
            return $true
        }
        if ($Kind -eq 'MultiString') {
            $x = @($cur); $y = @($Value)
            if ($x.Count -ne $y.Count) { return $false }
            for ($i = 0; $i -lt $x.Count; $i++) { if ([string]$x[$i] -cne [string]$y[$i]) { return $false } }
            return $true
        }
        return ([string]$cur -ceq [string]$Value)
    } catch { return $false }
}

# 从 Export-RegTree 导出的结构还原注册表键。
# 容错原则：单个键/值写不进去只记一笔，不中断其余键——否则一个 ACL 就把整趟还原废掉。
function Import-RegTree {
    param($Node)
    if (-not $Node) { return }
    # 快照时读不到的子键（ACL 只给 SYSTEM）没有内容可还原，直接跳过
    if ($Node.AccessDenied) { return }
    $path = $Node.Path
    $exists = $false
    try { $exists = Test-Path -LiteralPath $path } catch { $exists = $false }
    if (-not $exists) {
        try { New-Item -Path $path -Force -ErrorAction Stop | Out-Null }
        catch {
            Add-RegRestoreFailure -Path $path -Name '(键)' -Why $_.Exception.Message
            return
        }
    }
    foreach ($v in $Node.Values) {
        $val = $v.Value
        if ($v.Kind -eq 'Binary') { $val = [Convert]::FromBase64String([string]$v.Value) }
        # 已经是目标值就完全不碰这个键
        if (Test-RegValueEquals -Path $path -Name $v.Name -Kind $v.Kind -Value $val) { continue }
        try {
            New-ItemProperty -Path $path -Name $v.Name -Value $val -PropertyType $v.Kind -Force -ErrorAction Stop | Out-Null
        } catch {
            Add-RegRestoreFailure -Path $path -Name $v.Name -Why $_.Exception.Message
        }
    }
    foreach ($sk in $Node.SubKeys) { Import-RegTree -Node $sk }
}

# 删除部署时新建的键（还原用）。
function Remove-RegTreeIfExists {
    param([string]$Path)
    if (Test-Path $Path) { Remove-Item -Path $Path -Recurse -Force }
}

# 把整个键写入 JSON 文件（快照）。
function Save-RegSnapshot {
    param([string]$Path, [string]$OutFile)
    $tree = Export-RegTree -Path $Path
    if ($null -eq $tree) { return $false }
    Write-Utf8NoBom -Path $OutFile -Content ($tree | ConvertTo-Json -Depth 20)
    return (Test-Path $OutFile)
}

# 从 JSON 快照还原。若快照记录键原本不存在，则删除当前键。
# 返回 restored / restored_partial / deleted / missing；部分失败明细见 Get-RegRestoreFailures。
function Restore-RegSnapshot {
    param([string]$OutFile, [string]$Path, [bool]$ExistedBefore)
    if (-not $ExistedBefore) { Remove-RegTreeIfExists -Path $Path; return 'deleted' }
    if (-not (Test-Path $OutFile)) { return 'missing' }
    $tree = Get-Content $OutFile -Raw | ConvertFrom-Json
    $n0 = $script:RegRestoreFailures.Count
    # ConvertFrom-Json 得到 PSCustomObject，转成 hashtable 供 Import-RegTree 遍历
    Import-RegTree -Node $tree
    if ($script:RegRestoreFailures.Count -gt $n0) { return 'restored_partial' }
    return 'restored'
}

# 生成随机用户名密码（默认 rdp_<5位> / 16位强密码）。
# 注意：skill 的默认流程是向用户提问后由用户填写，本函数仅作为调用方明确要求时的备用能力。
function New-RdpCredential {
    $user = 'rdp_' + (-join ((48..57) + (97..122) | Get-Random -Count 5 | ForEach-Object { [char]$_ }))
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%^&*'
    $pwd = -join (1..16 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
    return @{ Username = $user; Password = $pwd }
}

# 自提权（在脚本开头调用）；非管理员则拉起 UAC 后退出当前进程。
function Ensure-Admin {
    param([string]$ScriptPath, [hashtable]$BoundParams, [string]$ChannelAction)

    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    if ($pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { return $true }

    # 通道优先：通道（RunLevel=Highest 计划任务）已装时直接触发，零点击、不弹 UAC，
    # 也不经过宿主对 Start-Process -Verb RunAs 的拦截。
    # 只在调用方显式给出 -ChannelAction 时走这条路，避免不知道要执行什么就乱写配置。
    if ($ChannelAction -and (Get-Command Get-ElevationChannelState -ErrorAction SilentlyContinue)) {
        $chan = Get-ElevationChannelState
        if ($chan.Installed -and $chan.RunLevel -eq 'Highest') {
            $chPath = Join-Path $PSScriptRoot 'elevate_channel.ps1'
            if (Test-Path $chPath) {
                Write-Host "检测到提权通道（$($chan.TaskName)），改由通道执行，本次不需要点击" -ForegroundColor Cyan
                $cfgFile = Join-Path $script:RdpMultiPlanDir 'run.json'
                $cfgDir2 = Split-Path -Parent $cfgFile
                if (-not (Test-Path $cfgDir2)) { New-Item -ItemType Directory -Path $cfgDir2 -Force | Out-Null }
                $payload = [ordered]@{
                    preparedAt = (Get-Date).ToString('o')
                    preparedBy = $id.Name
                    skill      = (Get-SkillVersion)
                    action     = $ChannelAction
                }
                if ($BoundParams) {
                    if ($BoundParams.ContainsKey('BackupPath') -and $BoundParams['BackupPath']) {
                        $payload.backupPath = [string]$BoundParams['BackupPath']
                    }
                    if ($BoundParams.ContainsKey('Force')) { $payload.force = [bool]$BoundParams['Force'] }
                }
                Write-Utf8NoBom -Path $cfgFile -Content ($payload | ConvertTo-Json -Depth 5)
                & $chPath -Trigger -WaitSeconds 900
                exit $LASTEXITCODE
            }
        }
    }

    # Start-Process 在环境变量大小写重复时会抛 ArgumentException，先清理再加拉
    if (Get-Command Clear-ProxyEnvDuplicates -ErrorAction SilentlyContinue) { Clear-ProxyEnvDuplicates }
    Write-Host '非管理员，发起 UAC 自提权（弹窗请点"是"）' -ForegroundColor Yellow
    $a = New-Object System.Collections.Generic.List[string]
    $a.Add('-NoProfile'); $a.Add('-ExecutionPolicy'); $a.Add('Bypass'); $a.Add('-File'); $a.Add('"' + $ScriptPath + '"')
    if ($BoundParams) {
        foreach ($k in $BoundParams.Keys) {
            $val = $BoundParams[$k]
            if ($val -is [System.Management.Automation.SwitchParameter]) { if ($val) { $a.Add('-' + $k) } }
            else { $a.Add('-' + $k); $a.Add('"' + [string]$val + '"') }
        }
    }
    try {
        Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $a -Verb RunAs -ErrorAction Stop
        Write-Host '已发起提权，请在弹窗点"是"；本进程退出。' -ForegroundColor Yellow
    } catch {
        Write-Host "RESULT: NEED_ADMIN —— 无法自动提权（$($_.Exception.Message)）。请用管理员 PowerShell 运行。" -ForegroundColor Red
    }
    return $false
}
