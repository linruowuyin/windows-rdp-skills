# 配置流程与原理

部署由脚本一键完成，本文说明每一步对系统做了什么，便于排障时判断"该有的改动有没有"。

## 主路径：rdpmulti（内存热补丁）

顺序固定：先破解并验证，再建账号。

| 步骤 | 系统改动 | 位置 |
|---|---|---|
| 1 快照 | 记录三处注册表、用户列表、服务启动类型 | `%ProgramData%\RdpMulti\backups\backup_rdpmulti_*` |
| 2 关更新（可选） | 更新服务改为 Disabled + `NoAutoUpdate=1` | `HKLM\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU` |
| 3 开远程桌面 + 防火墙 | `fDenyTSConnections=0`；建 `RDP-3389-TCP` 入站规则 | `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server` |
| 4 多会话策略 | `MaxInstanceCount=10`、`fSingleSessionPerUser=0` | `HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services` |
| 5 定位补丁点 | 用 PDB + 结构校验算出补丁门，写 `plan.json` | `C:\ProgramData\RdpMulti\plan.json` |
| 6 打补丁 | 注册开机任务并以 SYSTEM 触发 apply；只改进程内存 | 任务 `RdpMultiEnable` |
| 7 校验 | `rdpmulti check` + 3389 监听，**通过才继续** | — |
| 8 建远程用户 | 本地用户 + Remote Desktop Users 组，密码永不过期 | `New-LocalUser` / `Set-LocalUser` |
| 9 变更报告 | 生成改动/后果/未成功项清单 | `logs/report_deploy_latest.md` |

第 7 步失败就直接收尾（`APPLY_FAILED` / `CHECK`），第 8 步不会执行；没有账号信息时输出 `NEED_ACCOUNT`，稍后用 `maintain.ps1 -Action add-user` 补，不必重跑整套。

磁盘上的系统文件一个字节都不变，所以卸载/回滚只是注销任务加重启服务。

## 兜底路径：rdpwrap（改 ServiceDll）

| 步骤 | 系统改动 |
|---|---|
| 装 RDP Wrapper | 静默安装器把 `ServiceDll` 指向 `rdpwrap.dll` |
| 适配 ini | 替换 `rdpwrap.ini`，使偏移匹配本机 `termsrv.dll` |
| 之后 | 每次 dll 更新都要重跑 `resolve_ini.ps1` |

家庭版阉割了远程桌面服务端，两条路径都可用；Windows Server 原生多会话，跳过补丁与 ini，只做用户和策略。家庭版想先升专业版（原生 RDP 服务端、有 gpedit）走 `scripts\upgrade_edition.ps1`，流程与密钥口径见 `home-edition.md`。

## 关键认知

- 能否多用户登录，取决于补丁是否匹配本机 `termsrv.dll` 的**具体二进制**，与「限制连接数」策略无关。2023 年那批教程缺的正是这一步。
- rdpmulti 路径下 `termsrv.dll` 哈希不变，别拿「dll 有没有被改」当生效判据；判据是 `rdpmulti check` 退出码。
- 累积更新换 dll 后：rdpmulti 下次开机自动重算；rdpwrap 必须手动重跑 `resolve_ini.ps1`。
- 验证：`rdp_status.ps1` 看 `RESULT: HEALTHY`；兜底路径还可看 RDPConf 三项是否全绿。
- ini 的索引口径（二进制版本而非资源串）和偏移怎么来，见 `version-2026.md`——那是最常见的误判来源。

## 已知固有限制

- RDP 不传递鼠标绝对位置，游戏视角无法用鼠标转动。
- 远程会话下部分程序分辨率异常，优先本机登录使用。
- 物理会话被 RDP 顶掉后停止绘制，截屏类脚本可能拿到黑屏（见 `SKILL.md`「键鼠脚本场景要先说清的三件事」）。

## 关联文件

- 生态与偏移适配：`version-2026.md`
- 报错速查：`troubleshooting.md`
- 命令参考：`commands.md`

