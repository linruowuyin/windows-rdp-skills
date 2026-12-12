<#
.SYNOPSIS
    开机重放：TermService 启动后把内存补丁重新打上；dll 变了就先重新定位。
    由 SYSTEM 计划任务 RdpMultiEnable 在开机时执行，也可被 maintain.ps1 -Action reapply-patch 间接触发。
.DESCRIPTION
    为什么需要这个脚本而不是直接 apply：apply 只写 TermService 进程内存，Windows 更新
    会换 termsrv.dll，写死的偏移计划在下次开机时校验必然失败。这里先比对计划里的
    dll SHA256 与当前 dll，不一致就重新 resolve（内置 PDB 离线优先），再 apply。
    退出码与 rdpmulti 一致：0 成功 / 3 缺工具或写入失败 / 4 校验失败。
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Continue'
$skillRoot = Split-Path -Parent $PSScriptRoot
. (Join-Path $PSScriptRoot '_common.ps1')

$exe    = Join-Path $skillRoot 'assets\rdpmulti\rdpmulti.exe'
$symDir = Join-Path $skillRoot 'assets\rdpmulti\sym'
$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir ("rdpmulti_boot_{0}.log" -f (Get-Date -Format 'yyyyMMdd'))
function Log($m) { Write-SkillLog -Message $m -LogFile $log }

if (-not (Test-Path $exe)) { Log "FATAL: 缺少 rdpmulti.exe（$exe）"; exit 3 }
if (-not (Test-Path $script:RdpMultiPlanDir)) { New-Item -ItemType Directory -Path $script:RdpMultiPlanDir -Force | Out-Null }

$st = Get-RdpMultiState
$cur = $st.Dll
$curSha = if ($cur) { $cur.Sha256.Substring(0,12) } else { 'UNKNOWN' }
Log ("启动重放：计划={0} 当前dll={1}" -f $(if ($st.PlanBuild) { $st.PlanBuild } else { '无' }), $curSha)

# 计划缺失，或 dll 已换（Windows 更新），重新定位
if (-not $st.PlanExists -or $st.PlanStale) {
    $reason = if (-not $st.PlanExists) { '计划不存在' } else { 'dll 与计划不匹配' }
    Log "重新定位补丁点（$reason）..."
    $argsOffline = @('resolve', '--sym-dir', $symDir, '--out', $script:RdpMultiPlanPath, '--offline')
    $r = Invoke-External -FilePath $exe -Arguments $argsOffline -Hidden
    if ($r.ExitCode -ne 0) {
        Log ("离线定位失败（exit={0}），尝试联网取符号" -f $r.ExitCode)
        $argsOnline = @('resolve', '--sym-dir', $symDir, '--out', $script:RdpMultiPlanPath)
        $r = Invoke-External -FilePath $exe -Arguments $argsOnline -Hidden
    }
    if ($r.ExitCode -ne 0) {
        Log ("FATAL: 无法生成补丁计划（exit={0}）{1}" -f $r.ExitCode, $r.StdErr)
        exit 4
    }
    Log "计划已重建"
}

# 等 TermService 真正就绪再 apply。
# AtStartup 任务和系统服务是并行启动的，任务先跑时目标进程还不存在，
# apply 找不到进程会直接失败——表现就是"每次重启补丁都得手动补一次"，
# 而失败藏在开机日志里，用户只会觉得"重启后多会话又没了"。
# 注意别用 Get-Process -Name TermService：它跑在 svchost -k termsvcs 里，
# 没有同名进程，那样写会一直空等到超时。服务态要用 ProcessId 实际取。
$waitDeadline = (Get-Date).AddSeconds(120)
$waited = 0
$svcPid = 0
while ((Get-Date) -lt $waitDeadline) {
    $svcPid = 0
    try { $svcPid = [int](Get-CimInstance Win32_Service -Filter "Name='TermService'" -ErrorAction Stop).ProcessId } catch { }
    if ($svcPid -gt 0 -and (Get-Process -Id $svcPid -ErrorAction SilentlyContinue)) { break }
    Start-Sleep -Seconds 3
    $waited += 3
}
if ($svcPid -le 0) {
    Log ("WARN: 等待 {0}s 后 TermService 进程仍未就绪（PID=0），仍尝试 apply" -f $waited)
} elseif ($waited -gt 0) {
    Log ("等待 TermService 就绪 {0}s（PID={1}）" -f $waited, $svcPid)
}

$apply = Invoke-External -FilePath $exe -Arguments @('apply', '--plan', $script:RdpMultiPlanPath) -Hidden
# 开机竞争下第一次 apply 仍可能撞上游进程还没定型的瞬间，给两次重试。
# 只在失败时重试，成功照旧零开销。
for ($attempt = 1; $apply.ExitCode -ne 0 -and $attempt -le 2; $attempt++) {
    Log ("apply 失败（exit={0}），15s 后重试第 {1} 次" -f $apply.ExitCode, $attempt)
    Start-Sleep -Seconds 15
    $apply = Invoke-External -FilePath $exe -Arguments @('apply', '--plan', $script:RdpMultiPlanPath) -Hidden
}Log ("apply exit={0}" -f $apply.ExitCode)
$outLine = ($apply.StdOut -replace "`r?`n", ' | ')
$errLine = ($apply.StdErr -replace "`r?`n", ' | ')
if ($outLine) { Log "  $outLine" }
if ($apply.ExitCode -ne 0 -and $errLine) { Log "  $errLine" }

# 开机日志按天生成，保留 30 天
Get-ChildItem $logDir -Filter 'rdpmulti_boot_*.log' -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-30) } |
    Remove-Item -Force -ErrorAction SilentlyContinue

exit $apply.ExitCode
