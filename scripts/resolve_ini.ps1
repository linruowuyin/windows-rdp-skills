<#
.SYNOPSIS
    智能解析 rdpwrap.ini：确保本机 termsrv.dll 版本一定能被支持。
    决策链：拉社区最新 ini -> 检测本机版本 -> [命中]直接用 / [未命中]检索GitHub现成偏移 -> 检索不到则用内置 OffsetFinder 自动生成 -> 校验 -> 合并 -> 重启服务。
    全部可由 AI 静默执行；任何一步失败都输出明确状态字（PASS / FETCH_FAIL / GENERATED / SEARCH_HIT / CHECK / NEED_MANUAL）。
.EXAMPLE
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File resolve_ini.ps1
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File resolve_ini.ps1 -Proxy http://127.0.0.1:7890 -NoRestart
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File resolve_ini.ps1 -CheckOnly
#>
[CmdletBinding()]
param(
    [string]$Proxy,
    [switch]$NoRestart,
    [switch]$CheckOnly,
    [switch]$ForceGenerate,
    [string]$IniPath = 'C:\Program Files\RDP Wrapper\rdpwrap.ini'
)

$ErrorActionPreference = 'Stop'
$skillRoot = Split-Path -Parent $PSScriptRoot
$logDir = Join-Path $skillRoot 'logs'
New-Item -ItemType Directory -Path $logDir -Force | Out-Null
$log = Join-Path $logDir "resolve_ini_$(Get-Date -Format yyyyMMdd_HHmmss).log"
function Log($m) { Write-SkillLog -Message $m -LogFile $log }

$offsetExe = Join-Path $skillRoot 'assets\offset-finder\rdpwrap-offset-finder.exe'
$communityUrls = @(
    'https://raw.githubusercontent.com/sebaxakerhtc/rdpwrap.ini/master/rdpwrap.ini',
    'https://raw.githubusercontent.com/affinityv/INI-RDPWRAP/master/rdpwrap.ini'
)
$apiIssues = 'https://api.github.com/search/issues?q='
$termDll = Join-Path $env:SystemRoot 'System32\termsrv.dll'

# 知识库：缓存命中 / 源健康度 / 自愈历史；_common 提供代理探测与版本识别
. (Join-Path $PSScriptRoot '_common.ps1')
. (Join-Path $PSScriptRoot '_knowledge.ps1')


if ($CheckOnly) {
    Log '===== 只读检查模式 ====='
    $di = Get-TermsrvInfo
    Log ("termsrv.dll 资源版本 : " + $di.ResourceVersion)
    Log ("termsrv.dll 二进制版本: " + $di.BinaryVersion + "   <- rdpwrap.ini 按这个索引")
    Log ("SHA256               : " + $di.Sha256)
    if (Test-Path $iniPath) {
        $c = Get-Content $iniPath -Raw -Encoding UTF8
        Log ("ini 含 [$($di.BinaryVersion)] 且带偏移 : " + (Test-IniSection -IniText $c -Version $di.BinaryVersion -RequireOffsets))
        $cached = Get-CachedResolution -Sha256 $di.Sha256
        if ($cached) { Log ("知识库已有本机 dll 的解析结果: 版本 [$($cached.Version)] 来源 $($cached.Source)") }
        else { Log '知识库尚无本机 dll 的解析结果（首次解析或 dll 已更新）' }
    } else { Log '当前未安装 RDP Wrapper（无 ini）' }
    Log ("部署模式             : " + (Get-RdpMode))
    Log ("内置 OffsetFinder    : " + (Test-Path $offsetExe))
    Log '===== 检查结束（未修改任何设置） ====='
    exit 0
}

# 只有在需要真正部署（写 Program Files + 重启服务）时才提权；
# -NoRestart 模式下全程只读分析+写自身 logs，无需管理员，便于 AI 静默验证。
if ((-not $NoRestart) -and (-not (Test-Admin))) {
    Log '非管理员，尝试 UAC 自提权（仅部署阶段需要）...'
    $a = @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"' + $PSCommandPath + '"'))
    foreach ($k in $PSBoundParameters.Keys) {
        $val = $PSBoundParameters[$k]
        if ($val -is [System.Management.Automation.SwitchParameter]) { if ($val) { $a += ('-' + $k) } }
        else { $a += ('-' + $k); $a += ('"' + [string]$val + '"') }
    }
    Start-Process "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $a -Verb RunAs
    exit
}

# 探测代理：显式参数 > 进程环境变量 > 本机常见端口（不再假定 7890）
if (-not $Proxy) {
    $Proxy = Get-EffectiveProxy
    if ($Proxy) { Log "检测到可用代理: $Proxy" } else { Log '未检测到代理，将直连' }
}

# ---------- 1. 检测本机版本 ----------
$dllInfo = Get-TermsrvInfo
$resVer = $dllInfo.ResourceVersion
$binVer = $dllInfo.BinaryVersion
$sha = $dllInfo.Sha256
Log "本机 termsrv.dll: 资源版本=$resVer 二进制版本=$binVer SHA256=$sha"

# ---------- 2. 知识库命中：同一 dll 已解析过则直接复用（离线、秒级） ----------
if (-not $ForceGenerate) {
    $cached = Get-CachedResolution -Sha256 $sha
    if ($null -ne $cached) {
        Log "缓存命中: 版本=[$($cached.Version)] 来源=$($cached.Source) 保存于=$($cached.SavedAt)"
        $finalIni = $cached.IniFile
        $version = [string]$cached.Version
        $source = 'CACHED'
        $hitRaw = Get-Content $finalIni -Raw
        $cacheOk = $hitRaw -match "\[$([regex]::Escape($version))\]\r?\n" -and $hitRaw -match 'DefPolicyOffset'
        if (-not $cacheOk) {
            Log '缓存内容异常，忽略并重新解析'
            $cached = $null
        } else {
            $wrapperActive = ((Get-ItemProperty $script:TermSvcParamsKey -Name ServiceDll -ErrorAction SilentlyContinue).ServiceDll -match '(?i)rdpwrap|termwrap')
            if (-not $wrapperActive) {
                Log 'WARN: 本机未装 RDP Wrapper（ServiceDll 未指向 rdpwrap），ini 已就绪但不会生效；主路径请用 deploy_rdpmulti.ps1'
            }
            if (-not $NoRestart) {
                $iniDir = Split-Path $iniPath -Parent
                if (-not (Test-Path $iniDir)) { New-Item -ItemType Directory -Path $iniDir -Force | Out-Null }
                if (Test-Path $iniPath) { Copy-Item $iniPath "$iniPath.bak" -Force }
                Copy-Item $finalIni $iniPath -Force
                try { Stop-Service TermService -Force -ErrorAction Stop; Start-Sleep -Milliseconds 800; Start-Service TermService -ErrorAction Stop } catch {}
                Log '已从缓存部署并重启 TermService'
            } else { Log 'NoRestart: 缓存可用，未部署' }
            Add-HealRecord -Problem 'ini_resolve' -Action 'cache_hit' -Result 'ok' -Detail "sha=$sha version=$version"
            Log "RESULT: CACHED —— 版本 [$version] 来自知识库缓存，最终 ini: $finalIni"
            exit 0
        }
    }
}

# ---------- 3. 社区 ini：优先本地缓存（7天TTL），过期才联网 ----------
$communityIni = Join-Path $logDir 'rdpwrap_community.ini'
$ProgressPreference = 'SilentlyContinue'
$fetched = $false
$localIni = Get-CachedCommunityIni -MaxAgeDays 7
if ($localIni) {
    Copy-Item $localIni $communityIni -Force
    $fetched = $true
    Log "使用本地缓存 ini（7天内）: $((Get-Item $communityIni).Length) bytes，未联网"
}
if (-not $fetched) {
    $orderedSources = Get-HealthySources -Fallback $communityUrls
    foreach ($srcUrl in $orderedSources) {
        try {
            $params = @{ Uri=$srcUrl; OutFile=$communityIni; UseBasicParsing=$true; TimeoutSec=45; ErrorAction='Stop' }
            if ($Proxy) { $params['Proxy'] = $Proxy }
            Invoke-WebRequest @params
            if ((Get-Item $communityIni).Length -gt 1000) {
                $fetched = $true
                Update-SourceHealth -Url $srcUrl -Success $true
                Save-CachedCommunityIni -IniPath $communityIni | Out-Null
                Log "ini 拉取成功并缓存: $srcUrl ($((Get-Item $communityIni).Length) bytes)"
                break
            } else { throw '内容过短' }
        } catch {
            Update-SourceHealth -Url $srcUrl -Success $false
            Log "ini 源失败: $srcUrl — $($_.Exception.Message)"
        }
    }
}
# 全部源失败时，用知识库里最近一次成功的完整 ini 兜底
if (-not $fetched) {
    $idx = Read-KnowledgeIndex
    $anyCached = @($idx.resolutions | Sort-Object { $_.savedAt } -Descending) | Select-Object -First 1
    if ($anyCached -and (Test-Path (Join-Path $script:CacheDir $anyCached.iniFile))) {
        Copy-Item (Join-Path $script:CacheDir $anyCached.iniFile) $communityIni -Force
        $fetched = $true
        Add-HealRecord -Problem 'ini_source_down' -Action 'use_cached_ini' -Result 'ok' -Detail $anyCached.iniFile
        Log '所有在线源失败，已用知识库缓存 ini 兜底'
    }
}
# 再退一步：用随包附带的社区 ini 快照当 base（可能过期，但能提供 PatchCodes 与多数 build 段）
if (-not $fetched -and (Test-Path $script:CommunityIniCache)) {
    Copy-Item $script:CommunityIniCache $communityIni -Force
    $fetched = $true
    Add-HealRecord -Problem 'ini_source_down' -Action 'use_bundled_ini' -Result 'ok' -Detail 'bundled community snapshot'
    Log '在线源全部失败，使用随包社区 ini 快照兜底（可能过期，仅作 PatchCodes 基底）'
}

# ---------- 4. 用内置工具生成权威偏移（同时得到权威版本号 VS_FIXEDFILEINFO）----------
$genIni = Join-Path $logDir 'offset_generated.ini'
$genVersion = $null
if (-not (Test-Path $offsetExe)) { Log 'RESULT: NEED_MANUAL —— 内置 OffsetFinder 缺失，无法生成偏移（重新安装 skill）'; exit 2 }
try {
    $env:_NT_SYMBOL_PATH = "SRV*$(Join-Path $env:TEMP 'rdpwrap_symbols')*https://msdl.microsoft.com/download/symbols"
    $out = & $offsetExe $termDll 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0 -and $out -match '\[(\d+\.\d+\.\d+\.\d+)\]') {
        $genVersion = $Matches[1]
        # ini 首行带 BOM 会让 [Version] 段名变成 "\ufeff[Version]"，解析器认不出来。
        [IO.File]::WriteAllText($genIni, $out, (New-Object System.Text.UTF8Encoding($false)))
        Log "OffsetFinder 生成成功，权威版本段=[$genVersion]"
    } else { Log "OffsetFinder 生成失败(exit=$LASTEXITCODE): $out" }
} catch { Log "OffsetFinder 调用异常: $($_.Exception.Message)" }

# 版本段必须用 VS_FIXEDFILEINFO（二进制版本 9549），不是资源串（9949），否则永远匹配不上
$version = $binVer
if ($genVersion) { $version = $genVersion }
Log "采用版本段 [$version]（资源串 $resVer / 二进制 $binVer）"

# ---------- 4. 决策：社区命中 / 检索命中 / 自动生成 ----------
$source = $null
$customSection = $null
$communityHit = $false
if ($fetched) {
    $ci = Get-Content $communityIni -Raw
    if ($ci -match "\[$([regex]::Escape($version))\]\r?\n") { $communityHit = $true; $source = 'COMMUNITY' }
}

# 关键：VS_FIXEDFILEINFO 版本相同的 dll 可能有不同二进制（资源串版本不一致），
# 社区按版本号收录的段未必匹配本机 SHA256。因此只要 OffsetFinder 成功生成，
# 就优先用它（针对本机实时计算）；社区段仅作兜底与 PatchCodes 来源。
if ($communityHit -and -not $genVersion -and -not $ForceGenerate) {
    Log "决策: 社区 ini 已含 [$version] 且无法自动生成，采用社区段兜底"
    $finalIni = $communityIni
} else {
    if ($communityHit -and $genVersion) { Log "决策: 社区虽含 [$version]，但本机是可变体 dll，改用自动生成偏移（更可靠）" }
    else { Log "决策: 社区未收录 [$version]，进入自救（检索 + 自动生成）" }
    # 优先级：本机实时自动生成 > GitHub 检索(严格校验) > 社区兜底
    # 自动生成针对本机 SHA256 计算，最可靠，永远优先。
    $customSection = $null
    if ($genVersion) {
        $customSection = (Get-Content $genIni -Raw).Trim()
        $source = 'GENERATED'
        Log "采用本机实时生成的偏移 (GENERATED)"
    }
    # 4a. 仅当自动生成失败时，才检索 GitHub 现成偏移（且必须严格校验格式）
    if (-not $customSection -and $Proxy) {
        try {
            $q = [uri]::EscapeDataString('"' + $version + '" rdpwrap offset')
            $params = @{ Uri=($apiIssues + $q); UseBasicParsing=$true; TimeoutSec=30; ErrorAction='Stop' }
            if ($Proxy) { $params['Proxy'] = $Proxy }
            $resp = Invoke-RestMethod @params
            $escVer = [regex]::Escape($version)
            $sectionPattern = '(?s)\[' + $escVer + '\].*?(?=\r?\n\[|\z)'
            foreach ($item in $resp.items) {
                $body = [string]$item.body
                $m = [regex]::Match($body, $sectionPattern)
                if ($m.Success) {
                    $cand = $m.Value
                    if ($cand.Contains('SingleUserOffset') -and $cand.Contains('DefPolicyOffset') -and $cand.Contains('LocalOnlyOffset')) {
                        $customSection = $cand
                        $source = 'SEARCH_HIT'
                        Log "检索命中有效偏移: $($item.html_url)"
                        break
                    }
                }
            }
            if (-not $customSection) { Log "GitHub 检索未找到有效偏移" }
        } catch { Log "GitHub 检索失败: $($_.Exception.Message)" }
    }
    if (-not $customSection) { Log 'RESULT: NEED_MANUAL —— 既无法自动生成偏移，也未检索到有效结果（可换代理重试或等社区收录）'; exit 3 }
    # 4c. 合并：社区整份作底(提供最新PatchCodes) -> 剔除同名旧段 -> 追加自定义段
    #     关键：同版本号可能对应不同二进制，残留的旧段会先被匹配导致失败。
    $finalIni = Join-Path $logDir 'rdpwrap_final.ini'
    if ($fetched) { Copy-Item $communityIni $finalIni -Force }
    else { [IO.File]::WriteAllText($finalIni, '[PatchCodes]', (New-Object System.Text.UTF8Encoding($false))) }
    $baseLines = Get-Content $finalIni
    $outLines = New-Object System.Collections.Generic.List[string]
    $skip = $false
    $esc = [regex]::Escape($version)
    foreach ($ln in $baseLines) {
        if ($ln -match "^\[$esc(-SLInit)?\]\s*$") { $skip = $true; continue }
        if ($skip -and $ln -match '^\[') { $skip = $false }
        if (-not $skip) { $outLines.Add($ln) }
    }
    $outLines.Add('')
    $outLines.Add('; === auto-resolved by windows-rdp-multiuser skill (' + $source + ') ===')
    $outLines.Add('; target SHA256: ' + $sha)
    $customLines = ($customSection -split "`r?`n")
    foreach ($ln in $customLines) { $outLines.Add($ln) }
    [IO.File]::WriteAllLines($finalIni, $outLines, (New-Object System.Text.UTF8Encoding($false)))
    Log "已合并自定义偏移段到最终 ini ($source)；已剔除同名旧段"
}

# ---------- 5. 校验 ----------
$finalRaw = Get-Content $finalIni -Raw -Encoding UTF8
$checks = @{
    HasVersionSection = (Test-IniSection -IniText $finalRaw -Version $version)
    HasOffsets        = (Test-IniSection -IniText $finalRaw -Version $version -RequireOffsets)
    HasPatchCodes     = [bool]($finalRaw -match '\[PatchCodes\]')
    HasSingleUser     = [bool]($finalRaw -match 'SingleUserOffset')
    HasDefPolicy      = [bool]($finalRaw -match 'DefPolicyOffset')
    HasSLInit         = [bool]($finalRaw -match 'SLInitOffset')
}
$fail = $checks.Values -contains $false
Log "校验: $($checks | ConvertTo-Json -Compress)"
if ($fail) { Log 'RESULT: CHECK —— 最终 ini 缺关键段或偏移，未部署'; exit 4 }

# ---------- 6. 部署 + 重启 ----------
if (-not $NoRestart) {
    $iniDir = Split-Path $iniPath -Parent
    if (-not (Test-Path $iniDir)) { New-Item -ItemType Directory -Path $iniDir -Force | Out-Null }
    if (Test-Path $iniPath) { Copy-Item $iniPath "$iniPath.bak" -Force; Log '已备份原 ini -> rdpwrap.ini.bak' }
    Copy-Item $finalIni $iniPath -Force
    Log "已部署最终 ini 到 $iniPath"
    try { Stop-Service TermService -Force -ErrorAction Stop; Start-Sleep -Milliseconds 800; Start-Service TermService -ErrorAction Stop; Log 'TermService 已重启' }
    catch { Log "TermService 重启警告: $($_.Exception.Message)" }
} else { Log 'NoRestart: 已生成最终 ini 但未部署，位置: ' + $finalIni }

# ---------- 7. 沉淀成功经验到知识库 ----------
try {
    Save-CachedResolution -Sha256 $sha -Version $version -Source $source -IniPath $finalIni | Out-Null
    Add-HealRecord -Problem 'ini_resolve' -Action ([string]$source).ToLower() -Result 'ok' -Detail "sha=$sha version=$version"
    Log '已把本次成功解析写入知识库（下次同版本秒级命中）'
} catch { Log "知识库写入失败（不影响本次结果）: $($_.Exception.Message)" }

Log "RESULT: $source —— 版本段 [$version]，最终 ini: $finalIni"
