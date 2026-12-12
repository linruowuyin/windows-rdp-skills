# 排障速查

遇到问题先跑 `self_heal.ps1 -Check` 拿症状列表，再用 `-Fix` 自动修复。症状按当前部署模式分别产出，rdpmulti 与 rdpwrap 不会互相误判。

## rdpmulti（主路径）

| 症状 | 原因 | 处理 |
|---|---|---|
| `PATCH_NOT_APPLIED` | TermService 重启过，内存补丁丢了 | `maintain.ps1 -Action reapply-patch`，或 `self_heal -Fix` |
| `PLAN_STALE` | Windows 更新换了 termsrv.dll，计划偏移过期 | 同上；`reapply-patch` 会先重算偏移 |
| `PLAN_MISSING` | 计划文件被清或首次未生成 | `deploy_rdpmulti.ps1 -Repair` |
| `TASK_MISSING` | 开机任务被删/被杀软拦 | `deploy_rdpmulti.ps1 -Repair` 重建任务 |
| `APPLY_FAILED` | SYSTEM 任务执行失败 | 看 `logs/rdpmulti_boot_*.log`，多为符号不匹配或权限 |
| `NEED_PDB` | 该 build 无符号且联网失败 | 使能代理后重试；仍不行回落 `deploy.ps1` |
| 补丁生效但仍只能一个账号 | 账号不在 Remote Desktop Users 组 | `maintain.ps1 -Action add-user`（会自动补组） |
| 第二人登录把第一人踢掉 | `fSingleSessionPerUser` 未禁用，或补丁未生效 | `reg-get` 核对策略键；`rdp_status.ps1` 看补丁状态 |

## rdpwrap（兜底路径）

| 症状 | 原因 | 处理 |
|---|---|---|
| `[not supported]` | ini 无本机**二进制版本**的匹配段 | `resolve_ini.ps1`（缓存优先，无则现场生成） |
| `Listener state: Not listening` | PatchCodes 过期 / dll 被隔离 / ServiceDll 损坏 | ① `resolve_ini.ps1` ② 加白名单 ③ `sfc` ④ `fix-termsrv` |
| `WRAPPER_NOT_ACTIVE` | ServiceDll 未指向 rdpwrap.dll | 重装兜底路径，或改走 rdpmulti |
| `INI_MISSING` / `INI_NO_BUILD` | 未装 Wrapper / ini 缺段 | 装兜底路径，再 `resolve_ini.ps1` |
| `Can't found RDPW.dll` | 杀毒误报隔离 | 隔离区恢复，目录加白名单 |

## 通用

| 症状 | 原因 | 处理 |
|---|---|---|
| 3389 不通 | 端口未开或防火墙拦 | `self_heal -Fix`；`Get-NetTCPConnection -LocalPort 3389` 验证 |
| 连不上 | 地址或账号错、服务未起 | 用本机局域网 IP（`Get-NetIPAddress`），确认 TermService 运行 |
| 远程桌面开关灰色 | 注册表残留 | 核对 `fDenyTSConnections`，用 `enable-rdp` |
| 找不到远程桌面设置 | 家庭版阉割 | 转 `home-edition.md`；组策略用 `install-gpedit` |
| 连接数不够 | `MaxInstanceCount` 太小 | `reg-set` 改策略键 |
| 「内部错误」 | termsrv.dll 损坏或被改坏 | `sfc` → `fix-termsrv` → `resolve_ini.ps1` |
| 更新反复开启 | 更新服务自我恢复 | `maintain.ps1 -Action block-update` |
| 分辨率异常 / 鼠标不能转视角 | RDP 固有限制 | 本机登录；详见 `legacy-tools.md` |

## 排障顺序

1. `self_heal.ps1 -Check` 拿症状 → `-Fix` 自动修复并复检。
2. 修不了的输出 `NEED_HUMAN`，按上表找对应脚本。
3. `rdp_status.ps1` 复核最终状态。
4. 反复出现的同一症状先不要反复修——跑 `self_heal.ps1 -Report` 生成脱敏报告，贴到项目 issue，由维护者改脚本。

症状与版本记录在 `knowledge/heal_history.jsonl`（含 skill 版本、部署模式），可直接用于统计哪类问题最多。

