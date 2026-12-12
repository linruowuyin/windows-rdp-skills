# 方案生态与版本适配（2026-12）

Windows 客户端版默认只允许一个交互式会话。绕开这个限制有两条路，本 skill 默认走第一条，第二条保留为兜底。

## 方案取舍

| | rdpmulti（主） | rdpwrap（兜底） |
|---|---|---|
| 原理 | 按 PDB 符号 + 结构校验定位补丁门，直接写 TermService 进程内存 | `rdpwrap.dll` 替换 ServiceDll，按 ini 偏移表打运行时补丁 |
| 磁盘改动 | 无，`termsrv.dll` 哈希不变 | 改 ServiceDll、装 dll、写 ini |
| 版本依赖 | 需要匹配的 PDB，缺失时联网取 | 需要 ini 里有对应偏移段 |
| 抗更新 | 开机任务比对 dll SHA256，变了自动重算偏移 | 每次 dll 更新都要重跑 `resolve_ini.ps1` |
| 典型失败 | 无符号 + 断网 → `NEED_PDB` | ini 段不匹配 → `not supported` / 单会话 |
| 回滚 | 注销任务 + 重启 TermService | 卸载 + 还原 ini |

这张表就是「为什么默认不用 rdpwrap 那套」：rdpwrap 要往磁盘落地第三方 dll、改 `ServiceDll`，杀软误报 / 系统更新覆盖 / 卸载残留三个环节都会咬人，且每次 Windows 换 dll 都得等社区补 ini。

rdpmulti（`31i45/rdpmulti`，v0.3.0）CLI 只有 `check` / `resolve` / `apply`：`resolve` 允许联网取符号，`apply` 要求 SYSTEM（由开机任务执行）。本机（Win11 IoT 企业版 LTSC 26100）`check` 退出码 0，4 个补丁门全部命中：`single_user A96C9 / console_policy CA5B6 / max_sessions B6E38 / def_policy A68A7`——这是主路径「按 PDB 定位、不读版本表」的实测依据。

> 名字容易混：**rdprrap** 是另一个 Rust 重写项目，不是 rdpmulti。它的官方 v0.3.0 对本机 dll 报 `def_policy: NOT FOUND`，修复只在个人 fork、未发布，因此不采用。

## rdpwrap 生态（兜底路径）

原作者 `stascorp/rdpwrap` 已停更，社区维护分支是 `sebaxakerhtc/rdpwrap.ini`。2023 年教程里的 SuperRDP2 已不是正确路径。

| 用途 | 地址 |
|---|---|
| 最新 ini（raw，整份下载） | `https://raw.githubusercontent.com/sebaxakerhtc/rdpwrap.ini/master/rdpwrap.ini` |
| ini 仓库（看 History 支持到哪个 build） | `https://github.com/sebaxakerhtc/rdpwrap.ini` |
| 作者改版安装包 | `https://github.com/sebaxakerhtc/rdpwrap/releases` |

偏移查不到时不要手算——`scripts/resolve_ini.ps1` 会调内置的 OffsetFinder（`assets/offset-finder/`）按本机实际 dll 现场生成。

## 操作规则

1. ini 按 `[PatchCodes]` + 各 build 段组织。整份替换，不要只追加单个 build 段——新版 dll 可能需要新 PatchCodes。
2. 路径 `C:\Program Files\RDP Wrapper\rdpwrap.ini`。改动前停 TermService 并备份，改后重启。
3. 杀毒会误报隔离 `rdpwrap.dll`，需把 RDP Wrapper 目录加入 Defender / 第三方杀软白名单。
4. build 未收录时跑 `scripts/resolve_ini.ps1`，它生成偏移并合并，不等社区更新。

## 特殊版本提醒

- **Win11 Home 26100.8521 一类**：仅补 ini 不够，还需额外二进制 patch（`termsrv.dll` / `umrdp.dll` 若干跳转）并设 `StartRCM=1`、`fSingleSessionPerUser=0`。现象是「ini 显示 supported 但仍只能单会话 / 监听器起不来」，别盲目重装；rdpmulti 支持该 build 时优先改走主路径。
- **Windows Server**：原生多会话，无需补丁，跳过破解步骤，只做组策略 + 用户配置。
- **本机案例（2026-12-12，Win11 IoT 企业版 LTSC 26100）**：`termsrv.dll` 资源版本 `10.0.26100.9949`、二进制版本 `10.0.26100.9549`、SHA256 `E40261E4EE89F4DC9B4A3EA23B53631AAC2868D533A3930B92A9C821A2BF9456`。社区 ini 收录到 `9818` 就跳到 `32230+`，本机这块 dll 匹配不到；且它的 `CDefPolicy::Query` 用间接跳转门（`MOV;MOV;CMP;JNZ`），老版 OffsetFinder 只认直接 CMP，会报 `DefPolicyPatch pattern not found`。用内置的 v1.1-beta（纯 Python + iced-x86，专门修了间接跳转识别）现场生成成功，四个偏移 `LocalOnly 9CB81 / SingleUser A96FB / DefPolicy A689D / SLInit BD8B8`，相对已知 `9818` 段统一平移 `-0x2EE0`，说明只是代码段整体位移、补丁结构没变。这条链路已固化进 `resolve_ini.ps1`。

## 手动核查命令

排查时可手动执行，正常部署由脚本完成：

```powershell
# ini 按二进制版本索引，必须看 FileVersionRaw
(Get-Item C:\Windows\System32\termsrv.dll).VersionInfo.FileVersionRaw
(Get-Item C:\Windows\System32\termsrv.dll).VersionInfo.ProductVersion   # 资源串，参考用

# rdpmulti 主路径
& "$PSScriptRoot\..\assets\rdpmulti\rdpmulti.exe" check --plan 'C:\ProgramData\RdpMulti\plan.json'
Get-ScheduledTask -TaskName RdpMultiEnable | Get-ScheduledTaskInfo

# rdpwrap 兜底
Select-String 'C:\Program Files\RDP Wrapper\rdpwrap.ini' -Pattern '^\[10\.0\.26100\.'
```

兜底路径以 RDPConf 三项全绿（Installed / Listening / Fully supported）为成功标准；主路径以 `rdpmulti check` 退出码 0 为准。TermService 重启会中断在线连接，需在维护窗口执行。

## 来源与许可

`assets/` 与 `knowledge/` 下的都是第三方产物或其衍生数据，许可各自独立。逐项来源、许可全文位置、可否随包分发，见仓库根目录 **[`THIRD-PARTY-NOTICES.md`](../docs/THIRD-PARTY-NOTICES.md)**，此处不重复。
