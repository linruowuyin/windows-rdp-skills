# windows-rdp-skills

> **English readers**: this file is written in Chinese. The procedure is the same in any language — run the checkup first, then the deployment entry described below. Reply to the user in whichever language they used. Full English docs: [`README_EN.md`](docs/README_EN.md), and the skill `description` carries English triggers.

开第二个独立会话：**物理会话留给键鼠自动化脚本，你从 RDP 连另一个会话**，两边输入互不抢占。也用于多人同时登录。**先体检，再部署。**

| 能力 | 目录 | 一句话 | 权限 |
|---|---|---|---|
| 体检 | `checkup/` | 只读体检：能不能开第二个会话、缺什么、下一步做什么 | 普通用户 |
| 部署 | `.`（根） | 内存补丁为主、rdpwrap 兜底，带快照回滚与变更清单 | 管理员 |

入口是各自的 `SKILL.md`，按其中「行动映射」调用脚本，不要凭经验直接改注册表。

> 键鼠脚本场景：输入隔离与进程续跑都成立，但物理会话在 RDP 连上后会停止绘制，**靠截屏找图的脚本可能拿到黑屏**，交付前要实测那一步。

## 怎么装

仓库根 = 部署版 skill。**装 skill 不需要安装器**：把仓库 clone 到宿主的 `skills\` 目录即可（各宿主的准确路径、无 git 时的 zip 走法、升级与撤销部署，见 `README.md`「安装」与「撤销部署」）。装完提醒用户**新开会话**让宿主重新扫描 skill 目录。想让体检版独立可触发，把 `checkup\` 拷成同级目录 `windows-rdp-checkup`。

## 先跑体检

```powershell
checkup\scripts\checkup.ps1            # 只读，不改任何设置
checkup\scripts\checkup.ps1 -Report    # 生成可贴 issue 的脱敏报告
```

结论行：`RESULT: HEALTHY / DEGRADED / BLOCKED`。症状码（`RDP_DISABLED`、`NOT_DEPLOYED`、`PLAN_STALE`、`INI_NO_BUILD` …）与部署版 `self_heal.ps1` 同源，可直接对应修复动作。

## 再部署

- 全部逻辑在 `scripts/*.ps1`，PowerShell 5.1，无需 Python / Node
- 部署：`scripts/deploy_rdpmulti.ps1`（**先不要账号**），补丁校验通过后会输出 `NEED_ACCOUNT`，此时才问用户名密码
- 加账号：`$env:RDP_PASSWORD='..'` + `scripts/maintain.ps1 -Action add-user -Username <u>`
- 排障：`scripts/self_heal.ps1 -Check` / `-Fix` / `-Report`
- 状态以脚本结尾的 `RESULT: <状态>` 为准；部署完必须按 `deploy_report.ps1` 的变更清单逐项转述，包括「每一项是干什么用的、不生效会看到什么现象」

## 回滚 / 撤销 / 卸载（三个别搞混）

| 想干什么 | 用哪个 |
|---|---|
| 回到最近一次部署前，之后可能再部署 | `scripts/restore.ps1 -Force` |
| 回到最早一次部署前（当没装过），连提权通道一起注销 | `scripts/uninstall.ps1 -Force` |
| 只撤掉内存补丁，账号与 RDP 配置都留着 | `scripts/maintain.ps1 -Action remove-patch` |

想零点击跑前两个动作，用 `scripts/prepare_run.ps1 -Action restore|uninstall`。`maintain.ps1 -Action uninstall` 已废弃，会直接报错并指向正确入口——不要在它上面反复试。

## 提权（每台机器只需用户点一次）

Windows 只认「已提权的父进程」或「用户 UAC 确认」。但**计划任务能绕开这一步且不算漏洞**：注册一个 `RunLevel=Highest` 的任务之后，启动它不需要 UAC。

| 处境 | 动作 |
|---|---|
| `RdpMulti-Elevated` 任务已存在 | 直接用 `scripts/elevate_channel.ps1 -Trigger` 触发，**零点击**；`prepare_run.ps1` 检测到通道会自动这么做 |
| 通道没装、当前账户在管理员组 | 让用户双击 `run-as-admin.cmd` 一次，会顺手装好通道，此后永久免点击 |
| 通道没装、账户不在管理员组 | 右键 `run-as-admin.cmd` → 以管理员身份运行，输管理员密码 |

**不要反复试提权**：`Start-Process -Verb RunAs`、`cmd /c start`、`schtasks` 从 AI 终端发起通常会被宿主策略直接拒绝，重试不会变通。也不要替用户造桌面快捷方式或转发用的 `.cmd`——启动器就是仓库根的 `run-as-admin.cmd`。

## 约定

- 唯一必问项是远程账号的用户名和密码；连接数、是否关更新取默认值；不要自动生成密码
- 密码只走 `$env:RDP_PASSWORD`，不进命令行、不进日志与快照
- 新建账号是 `PasswordNeverExpires`：不用的账号必须 `remove-user` 删掉或 `uninstall`，删 skill 目录不会删账号
