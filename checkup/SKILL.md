---
name: windows-rdp-checkup
description: Windows 远程桌面只读体检——判定本机能否开第二个独立会话、缺什么、下一步做什么。适用于：键鼠自动化脚本抢走鼠标键盘想边跑边用电脑、远程桌面只能一个账号登录、第二个用户被踢、3389 连不上、RDPConf 显示 not supported、Listener 未监听、Windows 更新后远程桌面失效、想装多用户补丁但先想知道能不能装。零权限、零改动，不需要管理员，不写注册表、不启停服务，可先跑一遍再决定是否部署。检查项覆盖 termsrv.dll 双版本与 SHA256、rdpmulti/rdpwrap 部署状态、开机任务与补丁计划是否过期、MaxInstanceCount 与 fSingleSessionPerUser 策略、3389 监听、TermService 状态。English: read-only checkup for Windows multi-user RDP — whether a second independent session is possible, what is missing, and what to do next; inspects 3389 listening, TermService state, MaxInstanceCount / fSingleSessionPerUser policy and leftover artifacts. Triggers: RDP checkup, multi-user remote desktop diagnosis, RDP not working, 3389 not listening, single session limit.
version: 1.0.0
agent_created: true
---

# Windows 远程桌面体检（只读）

判断本机**现在能不能开多用户远程桌面**，以及缺什么。不带任何写操作。

## 边界（先讲清，避免用户担心）

- **不需要管理员**，普通用户即可完整运行。
- **不修改任何系统设置**：不写注册表、不启停服务、不注册任务、不写 `ProgramData`。
- 唯一的磁盘写入是 `-Report` 时把报告存进本 skill 自己的 `logs/`。
- 本 skill **不含任何 exe**，全部是 PowerShell 5.1 脚本。

需要动手修的时候，用部署版：同仓库根目录的 `SKILL.md`；若已装成独立 skill 则叫 `windows-rdp-multiuser`。两者都没装时，把 `..\scripts\deploy_rdpmulti.ps1` 指给用户。

## 行动映射

| 用户说什么 | 跑什么 | 怎么读结果 |
|---|---|---|
| 体检 / 检查能不能多用户 / 为什么只能一个账号 | `scripts/checkup.ps1` | 看 `RESULT:` 与「下一步」 |
| 远程桌面连不上 / 3389 不通 | `scripts/checkup.ps1` | 阻塞项里的 `RDP_DISABLED` / `PORT_NOT_LISTENING` |
| Windows 更新后失效 | `scripts/checkup.ps1` | `PLAN_STALE` = 偏移过期，`INI_NO_BUILD` = ini 缺本机版本 |
| 要反馈问题 / 提 issue | `scripts/checkup.ps1 -Report` | 把生成的 md 整份贴出去 |
| 其他 agent 要程序化消费 | `scripts/checkup.ps1 -Json` | stdout 是 JSON |

## 状态字

| RESULT | 含义 | 下一步 |
|---|---|---|
| `NOT_DEPLOYED` | **还没装**（不是故障） | 说一声「装」即可；输出里会讲清装完能得到什么 |
| `HEALTHY` | 多用户远程桌面可用 | 无需改动；要加账号用部署版的 `maintain.ps1 -Action add-user` |
| `DEGRADED` | 能连但不完整（多为策略项） | 按「明细」里的建议改，或直接跑部署版 `-Repair` |
| `BLOCKED` | 已装但当前不可用，有阻塞项 | 看阻塞项症状码，`-Repair` 或按建议改 |

未部署时不铺派生症状（3389 不监听、MaxInstanceCount 未配置都是「没装」的必然结果），只给一段说明。

## 症状码对照

| 码 | 含义 | 归属 |
|---|---|---|
| `RDP_DISABLED` | `fDenyTSConnections=1`，远程桌面被关 | 基础项 |
| `SERVICE_MISSING` / `SERVICE_STOPPED` | TermService 不存在 / 未运行 | 基础项 |
| `PORT_NOT_LISTENING` | 3389 无监听 | 基础项 |
| `MAX_SESSIONS_LOW` | `MaxInstanceCount` 未配或 ≤1 | 策略 |
| `SINGLE_SESSION_ON` | `fSingleSessionPerUser=1`，同账号不能多会话 | 策略 |
| `NOT_DEPLOYED` | 既无 rdpmulti 任务也无 RDP Wrapper | 方案 |
| `PLAN_MISSING` / `PLAN_STALE` | 补丁计划缺失 / 与当前 dll 不匹配 | 方案 rdpmulti |
| `TASK_MISSING` / `TASK_FAILED` | 开机任务缺失 / 上次执行失败（**仅管理员能看到**） | 方案 rdpmulti |
| `TASK_UNVERIFIED` | 普通权限枚举不到 SYSTEM 任务，存在性需管理员确认 | 方案 rdpmulti |
| `PATCH_UNVERIFIED` | 只读版无法验证内存补丁（需读进程内存） | 方案 rdpmulti |
| `INI_MISSING` / `INI_NO_BUILD` | rdpwrap.ini 缺失 / 缺本机版本段 | 方案 rdpwrap |
| `WRAPPER_NOT_ACTIVE` | `ServiceDll` 未指向 wrapper（常被杀软隔离） | 方案 rdpwrap |
| `RESIDUE_PROFILE` | 账号已删，`C:\Users\<名字>` 与 ProfileList 项还在 | 残留 |
| `RESIDUE_RUNTIME` | 未部署但 `ProgramData\RdpMulti` 下还有上轮的运行时文件 | 残留 |

`RESIDUE_*` 查的是「上一轮留下了什么」：账号已删但 ProfileList 里还挂着项、用户目录的 ACL 绑着已失效的 SID（连 `icacls` 都会拒绝访问）。重建同名账号会拿到新 SID，首次登录只能改建出 `<名字>.<计算机名>`，卸载时容易被误删。

症状码与部署版 `self_heal.ps1` **同源**，所以体检结果可以直接对应修复动作。

## 关键判定口径

两条以前踩过的坑，这里写死：

1. **版本号看二进制版本，不看资源串。** `termsrv.dll` 的资源版本是 `10.0.26100.9949`，但 `rdpwrap.ini` 按 `10.0.26100.9549` 索引。拿资源串去查 ini 一定误判成 `not supported`。`checkup.ps1` 两行都打印，比对时认「二进制版本」。
2. **先定模式再判症状。** `rdpmulti`（内存补丁，看任务/计划）和 `rdpwrap`（看 `ServiceDll` + ini）判据完全不同，混用就会互相误报。

## 不做的事

- 不验证内存补丁是否真在生效 —— 这要读 `TermService` 进程内存，需管理员 + `rdpmulti.exe`，超出只读边界。输出 `PATCH_UNVERIFIED` 如实说明，不给假结论。
- 不判定「这个 build 有没有可用偏移」 —— 需要实际跑一次定位。`checkup` 只报「ini 里有没有段」，能不能现场生成由部署版的 `resolve_ini.ps1` 决定。
- 不自动修任何东西。修是部署版的职责。

