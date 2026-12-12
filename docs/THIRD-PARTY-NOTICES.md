# 第三方组件来源与许可

本仓库的**非商业许可**（见 `LICENSE`）只覆盖作者原创部分（`SKILL.md`、`AGENTS.md`、`README.md`、`checkup/`、`references/`、`scripts/`、`run-as-admin.cmd`、`install-channel.cmd`、`.claude-plugin/` 及根目录文件）。该许可禁止商业使用，也禁止任何形式的**付费分享与平台售卖**（含以搬运费、整理费、网盘会员费等名义收费，及在闲鱼等平台出售、代下、代部署）。

`assets/` 与 `knowledge/` 下的文件是第三方产物或其衍生数据，各自授权独立于本仓库，**不适用本仓库许可**。下表于 2026-12-12 逐一实查上游仓库 LICENSE 得出，不采信二次转载说明。

> `checkup/`（只读体检版）**不含任何第三方二进制**，全部是原创 PowerShell 脚本，完全适用本仓库许可，可单独分发。

## 清单

| 组件 | 仓库内文件 | 体积 | 上游 | 许可 | 可否随包分发 |
|---|---|---|---|---|---|
| **rdpmulti** v0.3.0 | `assets/rdpmulti/rdpmulti.exe` | 1.1 MB | `github.com/31i45/rdpmulti` | **MIT** © 2026 31i45 | ✅ 可分发，须附版权与许可声明 |
| **RDP Wrapper Library**（sebaxakerhtc MOD，含安装器与 DLL） | `assets/RDPW_Installer.exe` | 2.5 MB | `github.com/sebaxakerhtc/rdpwrap`，派生自 `stascorp/rdpwrap` | 上游 **Apache-2.0**；该 fork 未单独放置 LICENSE，按派生作品沿用 Apache-2.0 | ✅ 可分发，须附全文并署名原作者 |
| **RDPWrap Offset Finder** v1.1-beta | `assets/offset-finder/rdpwrap-offset-finder.exe` | 9.7 MB | `github.com/bobotechnology/RDPWrapOffsetFinder` | **MIT** © 2024 bobo | ✅ 可分发，须附版权与许可声明 |
| **SimpleRemote** 1.3.1 | `assets/SimpleRemote/SimpleRemote.exe` | 2.9 MB | `github.com/beckzhu/SimpleRemote` | **Apache-2.0** | ✅ 可分发，须附全文并署名原作者（SHA256 `daca8483024fb1667afce8f54ad60cd2a0f3c70f8d950bab28077df4afcacb85`） |
| **termsrv.pdb**（符号文件） | `assets/rdpmulti/sym/termsrv.pdb` | 1.8 MB | Microsoft Symbol Server | 微软符号服务器条款 | 随包用于完全离线，省掉首次 resolve 的 1.8 MB 下载 |
| **rdpwrap.ini** 社区偏移表 | `knowledge/rdpwrap_community_cached.ini` | 568 KB | `github.com/sebaxakerhtc/rdpwrap.ini` | 上游无 LICENSE 文件 | 作为偏移数据的本地缓存随包，缺失时 `resolve_ini.ps1` 会去上游拉取 |

## 关于 SimpleRemote

`assets/SimpleRemote/SimpleRemote.exe` 是**随包分发**的第三方程序（1.3.1，2019 年后停更，Apache-2.0）。

`simpleremote_import.ps1` / `setup_clients.ps1` 用它做两件事：从它的 Costura 资源里解出内嵌的 LiteDB 4.1.4 与空库模板，然后往 `Data\RemoteItems.db` 里写连接项。**不启动它的 GUI、不改它的 exe、不联网。**

为什么自带而不是让用户自己找：连接列表本该是「装完就有」的东西，让使用者先去下载一个 2019 年的第三方工具包，是把维护者的便利转嫁给使用者。3 MB 的代价换掉一整个前置步骤，划算。

想用别的版本就传 `-BundlePath <含 SimpleRemote.exe 的目录>`，自带那份不会被改动。

## 合规附件

| 文件 | 用途 |
|---|---|
| `LICENSE` | 本仓库原创部分的非商业许可全文 |
| `licenses/MIT-rdpmulti.txt` | rdpmulti 的 MIT 原文 + 版权行，随 `rdpmulti.exe` 分发所必需 |
| `licenses/MIT-rdpwrap-offset-finder.txt` | Offset Finder 的 MIT 原文 + 版权行 |
| `licenses/Apache-2.0.txt` | Apache-2.0 全文，随 `RDPW_Installer.exe` 分发所必需 |

## Apache-2.0 的三项署名义务

分发 `RDPW_Installer.exe` 时：随附许可证全文（已放 `licenses/Apache-2.0.txt`）、保留原始版权声明、若上游存在 `NOTICE` 文件需一并转达。`stascorp/rdpwrap` 没有 `NOTICE` 文件，因此无需额外转达，但在 README 中署名原作者 **Stas'M** 与 MOD 作者 **sebaxakerhtc** 是必要的（README 已包含）。

## 免责

本仓库提供的是自动化配置脚本，不包含任何绕过授权的机制。多会话能力依赖上述第三方组件对 `termsrv.dll` 的运行时修改，**该行为可能与 Microsoft 的授权条款冲突**，仅建议在自有设备、自有授权范围内使用。商用或对外提供服务前，请自行确认各组件条款与当地法律要求。作者不对使用后果承担责任。

