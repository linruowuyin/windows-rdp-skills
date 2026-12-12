<#
.SYNOPSIS
    skill 自维护知识库：按 dll SHA256 缓存已验证的 ini，记录源健康度，记录自愈历史。
    被 resolve_ini.ps1 / self_heal.ps1 引用，不单独执行。
    设计原则：索引损坏自动重建、缓存按内容寻址、每次成功解析自动沉淀。
#>

$script:KnowledgeRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'knowledge'
$script:IndexFile = Join-Path $script:KnowledgeRoot 'index.json'
$script:CacheDir = Join-Path $script:KnowledgeRoot 'cache'
$script:HealLog = Join-Path $script:KnowledgeRoot 'heal_history.jsonl'

function Ensure-KnowledgeStore {
    New-Item -ItemType Directory -Path $script:CacheDir -Force | Out-Null
    if (-not (Test-Path $script:IndexFile)) {
        $fresh = [ordered]@{
            schema = 1
            updated = (Get-Date).ToString('o')
            resolutions = @()
            sources = @()
        }
        $fresh | ConvertTo-Json -Depth 10 | Set-Content $script:IndexFile -Encoding UTF8
    }
}

function Read-KnowledgeIndex {
    Ensure-KnowledgeStore
    try {
        $idx = Get-Content $script:IndexFile -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($null -eq $idx.resolutions) { $idx | Add-Member -NotePropertyName resolutions -NotePropertyValue @() -Force }
        if ($null -eq $idx.sources) { $idx | Add-Member -NotePropertyName sources -NotePropertyValue @() -Force }
        return $idx
    } catch {
        # 索引损坏：备份后重建，缓存 ini 文件不删（按 SHA 命名，仍可再用）
        $bad = "$($script:IndexFile).corrupt.$(Get-Date -Format yyyyMMddHHmmss)"
        try { Copy-Item $script:IndexFile $bad -Force } catch {}
        $fresh = [ordered]@{ schema=1; updated=(Get-Date).ToString('o'); resolutions=@(); sources=@() }
        $fresh | ConvertTo-Json -Depth 10 | Set-Content $script:IndexFile -Encoding UTF8
        return $fresh
    }
}

function Write-KnowledgeIndex {
    param($Index)
    $Index.updated = (Get-Date).ToString('o')
    $Index | ConvertTo-Json -Depth 10 | Set-Content $script:IndexFile -Encoding UTF8
}

# 按 SHA256 查缓存；返回含 IniFile 绝对路径的对象，未命中或缓存文件丢失返回 $null
function Get-CachedResolution {
    param([Parameter(Mandatory=$true)][string]$Sha256)
    $idx = Read-KnowledgeIndex
    $hit = @($idx.resolutions | Where-Object { $_.sha256 -eq $Sha256 }) | Select-Object -First 1
    if ($null -eq $hit) { return $null }
    $cachedFile = Join-Path $script:CacheDir ([string]$hit.iniFile)
    if (-not (Test-Path $cachedFile)) { return $null }
    return [pscustomobject]@{
        Sha256 = $hit.sha256
        Version = $hit.version
        Source = $hit.source
        SavedAt = $hit.savedAt
        IniFile = $cachedFile
    }
}

# 成功解析后沉淀：把最终 ini 存为 <sha>.ini，并写入/更新索引
function Save-CachedResolution {
    param(
        [Parameter(Mandatory=$true)][string]$Sha256,
        [Parameter(Mandatory=$true)][string]$Version,
        [Parameter(Mandatory=$true)][string]$Source,
        [Parameter(Mandatory=$true)][string]$IniPath
    )
    Ensure-KnowledgeStore
    $iniName = "$Sha256.ini"
    Copy-Item $IniPath (Join-Path $script:CacheDir $iniName) -Force
    $idx = Read-KnowledgeIndex
    $list = @($idx.resolutions | Where-Object { $_.sha256 -ne $Sha256 })
    $list += [pscustomobject]@{
        sha256 = $Sha256
        version = $Version
        source = $Source
        savedAt = (Get-Date).ToString('o')
        iniFile = $iniName
    }
    $idx | Add-Member -NotePropertyName resolutions -NotePropertyValue $list -Force
    Write-KnowledgeIndex $idx
    return $true
}

# 源健康度：取按成功率排序的 URL 列表（从未记录的源排前面，给新源机会）
# 社区 ini 本地缓存：避免每次都联网下载 580KB。TTL 默认 7 天。
$script:CommunityIniCache = Join-Path $script:KnowledgeRoot 'rdpwrap_community_cached.ini'
$script:CommunityIniStamp = Join-Path $script:KnowledgeRoot 'rdpwrap_community_stamp.txt'

function Get-CachedCommunityIni {
    param([int]$MaxAgeDays = 7)
    if (-not (Test-Path $script:CommunityIniCache)) { return $null }
    if (-not (Test-Path $script:CommunityIniStamp)) { return $null }
    $stamp = (Get-Content $script:CommunityIniStamp -Raw).Trim()
    $age = (Get-Date) - [datetime]$stamp
    if ($age.TotalDays -gt $MaxAgeDays) { return $null }
    if ((Get-Item $script:CommunityIniCache).Length -lt 1000) { return $null }
    return $script:CommunityIniCache
}

function Save-CachedCommunityIni {
    param([Parameter(Mandatory=$true)][string]$IniPath)
    Ensure-KnowledgeStore
    Copy-Item $IniPath $script:CommunityIniCache -Force
    (Get-Date).ToString('o') | Set-Content $script:CommunityIniStamp -Encoding UTF8
    return $true
}

function Get-HealthySources {
    param([string[]]$Fallback)
    $idx = Read-KnowledgeIndex
    $scored = @($idx.sources | ForEach-Object {
        $ok = [int]$_.ok
        $fail = [int]$_.fail
        $total = $ok + $fail
        $rate = if ($total -gt 0) { $ok / $total } else { 0.5 }
        [pscustomobject]@{ Url = [string]$_.url; Rate = $rate; Tried = $total }
    })
    $known = @($scored | Sort-Object -Property @{Expression='Rate';Descending=$true}, @{Expression='Tried';Descending=$true} | ForEach-Object { $_.Url })
    $all = @($known) + @($Fallback | Where-Object { $known -notcontains $_ })
    return @($all | Select-Object -Unique)
}

function Update-SourceHealth {
    param([Parameter(Mandatory=$true)][string]$Url, [bool]$Success)
    $idx = Read-KnowledgeIndex
    $list = @($idx.sources | Where-Object { $_.url -ne $Url })
    $old = @($idx.sources | Where-Object { $_.url -eq $Url }) | Select-Object -First 1
    $ok = if ($null -eq $old) { 0 } else { [int]$old.ok }
    $fail = if ($null -eq $old) { 0 } else { [int]$old.fail }
    if ($Success) { $ok++ } else { $fail++ }
    $list += [pscustomobject]@{
        url = $Url
        ok = $ok
        fail = $fail
        lastAt = (Get-Date).ToString('o')
    }
    $idx | Add-Member -NotePropertyName sources -NotePropertyValue $list -Force
    Write-KnowledgeIndex $idx
}

# 自愈历史：追加一条 JSON 行，供 AI 判断某问题是否反复出现。
# 同时记录 skill 版本与部署模式，便于维护者按版本聚合线上反馈。
function Add-HealRecord {
    param(
        [string]$Problem,
        [string]$Action,
        [string]$Result,
        [string]$Detail = ''
    )
    Ensure-KnowledgeStore
    $ver = ''
    $mode = ''
    if (Get-Command Get-SkillVersion -ErrorAction SilentlyContinue) { $ver = Get-SkillVersion }
    if (Get-Command Get-RdpMode -ErrorAction SilentlyContinue) { $mode = Get-RdpMode }
    $rec = [ordered]@{
        at = (Get-Date).ToString('o')
        ver = $ver
        mode = $mode
        problem = $Problem
        action = $Action
        result = $Result
        detail = $Detail
    }
    Add-Content $script:HealLog ($rec | ConvertTo-Json -Compress -Depth 6) -Encoding UTF8
}

# 统计某问题最近发生次数，用于判断是否需要上报人工
function Get-HealProblemCount {
    param([string]$Problem, [int]$SinceDays = 7)
    if (-not (Test-Path $script:HealLog)) { return 0 }
    $cutoff = (Get-Date).AddDays(-$SinceDays)
    $n = 0
    foreach ($line in (Get-Content $script:HealLog -Encoding UTF8)) {
        try {
            $r = $line | ConvertFrom-Json
            if ($r.problem -eq $Problem -and ([datetime]$r.at) -ge $cutoff) { $n++ }
        } catch {}
    }
    return $n
}
