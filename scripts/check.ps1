<#
.SYNOPSIS
    仓库自检：语法、PS1 编码、版本号、文档锚点与相对链接。
    本地与 CI 跑同一份，避免两边规则漂移。
.EXAMPLE
    powershell -NoProfile -File scripts\check.ps1
#>
[CmdletBinding()]
param([switch]$Quiet)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Push-Location $root
$script:fail = 0

function Report([string]$File, [string]$Message, [int]$Line = 0) {
    $script:fail++
    if ($env:GITHUB_ACTIONS) {
        $loc = if ($Line) { "file=$File,line=$Line" } else { "file=$File" }
        Write-Host "::error $loc::$Message"
    } else {
        $where = if ($Line) { "$File`:$Line" } else { $File }
        Write-Host "  [X] $where — $Message" -ForegroundColor Red
    }
}

try {
    # ---------- 1. 语法 ----------
    if (-not $Quiet) { Write-Host '[1/4] PowerShell 语法' -ForegroundColor Cyan }
    Get-ChildItem -Recurse -Filter *.ps1 | ForEach-Object {
        $err = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$err)
        if ($err.Count -gt 0) {
            $rel = $_.FullName.Substring($root.Length + 1)
            Report $rel $err[0].Message $err[0].Extent.StartLineNumber
        }
    }

    # ---------- 2. PS1 编码 ----------
    # PS 5.1 读无 BOM 的 UTF-8 会按当前 ANSI 代码页解析，中文注释和字符串直接坏掉。
    if (-not $Quiet) { Write-Host '[2/4] PS1 编码' -ForegroundColor Cyan }
    Get-ChildItem -Recurse -Filter *.ps1 | ForEach-Object {
        $bytes = [IO.File]::ReadAllBytes($_.FullName)
        $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
        $nonAscii = $false
        foreach ($b in $bytes) { if ($b -ge 0xC0) { $nonAscii = $true; break } }
        if ($nonAscii -and -not $bom) {
            Report ($_.FullName.Substring($root.Length + 1)) '含非 ASCII 字符但缺少 BOM，PS 5.1 下会乱码'
        }
    }

    # ---------- 3. 版本号一致 ----------
    if (-not $Quiet) { Write-Host '[3/4] 版本号' -ForegroundColor Cyan }
    $v1 = (Select-String -Path 'SKILL.md' -Pattern '^version:\s*(\S+)').Matches
    $v2 = (Select-String -Path 'checkup/SKILL.md' -Pattern '^version:\s*(\S+)').Matches
    # Get-Content -Raw 在 PS 5.1 下按 ANSI 读，JSON 里的中文会乱掉，必须显式 UTF-8
    $marketJson = [IO.File]::ReadAllText((Join-Path $root '.claude-plugin/marketplace.json'), [Text.Encoding]::UTF8)
    $v3 = ($marketJson | ConvertFrom-Json).metadata.version
    $s1 = if ($v1.Count) { $v1[0].Groups[1].Value } else { '' }
    $s2 = if ($v2.Count) { $v2[0].Groups[1].Value } else { '' }
    if (-not $s1) { Report 'SKILL.md' '找不到 version 字段' }
    if (-not $s2) { Report 'checkup/SKILL.md' '找不到 version 字段' }
    if ($s1 -ne $s2 -or $s1 -ne $v3) {
        Report '版本号' "三处不一致：SKILL.md=$s1 checkup=$s2 marketplace=$v3"
    } elseif (-not $Quiet) {
        Write-Host "  $s1" -ForegroundColor DarkGray
    }

    # ---------- 4. 文档 ----------
    if (-not $Quiet) { Write-Host '[4/4] 文档锚点与相对链接' -ForegroundColor Cyan }
    Get-ChildItem -Recurse -Filter *.md | ForEach-Object {
        $rel = $_.FullName.Substring($root.Length + 1)
        $text = Get-Content $_.FullName -Raw -Encoding UTF8
        $dir = $_.DirectoryName

        $fences = ([regex]::Matches($text, '(?m)^```')).Count
        if ($fences % 2 -ne 0) { Report $rel "代码块未闭合（$fences 个围栏）" }

        foreach ($m in [regex]::Matches($text, '\]\((?!https?://|#|mailto:)([^)#]+)')) {
            if (-not (Test-Path (Join-Path $dir $m.Groups[1].Value))) {
                Report $rel "链接指向不存在的文件 $($m.Groups[1].Value)"
            }
        }

        $slugs = [regex]::Matches($text, '(?m)^#{2,4}\s+(.+)$') | ForEach-Object {
            ($_.Groups[1].Value -replace '[^\w\s\u4e00-\u9fff\-]', '').Trim().ToLower() -replace '\s+', '-'
        }
        foreach ($m in [regex]::Matches($text, '\]\(#([^)]+)\)')) {
            if ($slugs -notcontains $m.Groups[1].Value) {
                Report $rel "锚点 #$($m.Groups[1].Value) 没有对应标题"
            }
        }
    }
} finally {
    Pop-Location
}

Write-Host ''
if ($script:fail -gt 0) {
    Write-Host "FAILED —— $($script:fail) 个问题" -ForegroundColor Red
    exit 1
}
Write-Host 'PASS' -ForegroundColor Green
