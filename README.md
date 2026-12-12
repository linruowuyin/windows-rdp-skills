<div align="center">

# windows-rdp-skills

[![License](https://img.shields.io/github/license/linruowuyin/windows-rdp-skills?label=License&color=orange)](./LICENSE)
[![Stars](https://img.shields.io/github/stars/linruowuyin/windows-rdp-skills?label=Stars&color=yellow)](https://github.com/linruowuyin/windows-rdp-skills/stargazers)

**让物理会话留给键鼠自动化脚本，你从远程连另一个会话用电脑。**

</div>

---

<div align="center">

**简体中文** | [English](./docs/README_EN.md)

</div>

---

比如你写了个脚本在本机跑，它抢走鼠标键盘，人就动不了电脑了。开第二个会话之后，脚本留在物理会话里继续跑，你 RDP 连进另一个会话干活。多人共用一台机器也是这套机制，只是场景少见些。

仓库里有两个 skill：根目录的部署版，和 `checkup/` 里的只读体检版。体检版跟着一起来，不用单独装。

👉 [安装](#安装) · [用法](#用法) · [双击装](#不用-agent双击装) · [撤销部署](#撤销部署) · [和 DesktopTwin 比](#和-desktoptwin-比) · [遇到问题](#遇到问题)

## 功能

* 主路径是内存热补丁，只写 `TermService` 的进程内存，磁盘上 `termsrv.dll` 的哈希和签名都不变
* rdpwrap 兜底路径：主路径拿不到 PDB 时走这条，社区 ini 没收录本机 build 就现场算偏移
* 家庭版切专业版：只改版本不激活，切完走主路径；不想切就用 rdpwrap
* 体检不需要管理员，只读，几十秒出结果
* 开机任务会重放补丁；Windows 更新换了 dll 就自动重算偏移
* 部署前拍快照，能回滚
* 部署完给一份变更清单：改了哪些键、原值是什么、哪一步没成功
* 提权通道装一次，之后部署、修复、还原、卸载都不再点确认
* 桌面图标一键连（本机自连 / 局域网），密码存进凭据管理器

## 系统需求

1. Windows 10 或 11，x64 客户端版。Server 原生多会话，不需要补丁
2. PowerShell 5.1，系统自带
3. 部署、还原、卸载要管理员权限，体检不要

家庭版也能用：先切到专业版（`upgrade_edition.ps1`，只改版本不激活），再走主路径；不想切就直接走 rdpwrap 那条路。同一账户同时开多个会话只在 rdpwrap 路径下成立，rdpmulti 路径下会被顶掉。

## 安装

三条命令，按宿主选一条。

**WorkBuddy**

```powershell
git clone https://github.com/linruowuyin/windows-rdp-skills "$env:USERPROFILE\.workbuddy\skills\windows-rdp-multiuser"
```

**Claude Code**

```bash
git clone https://github.com/linruowuyin/windows-rdp-skills ~/.claude/skills/windows-rdp-multiuser
```

也可以走 plugin marketplace：`/plugin marketplace add linruowuyin/windows-rdp-skills`。

**Codex / Cursor**

```bash
git clone https://github.com/linruowuyin/windows-rdp-skills
```

这类宿主不扫 `skills/` 目录，clone 到哪都行，让它读仓库根的 `AGENTS.md`。

装完要新开一个会话。技能列表是会话启动时扫一次的，当前会话不会热加载新装进来的目录。

没装 git 就下 zip。以 WorkBuddy 为例，其他宿主把 `$dst` 换成上面那条命令里的路径：

```powershell
$z = "$env:TEMP\rdp.zip"; $d = "$env:TEMP\rdp"
$dst = "$env:USERPROFILE\.workbuddy\skills\windows-rdp-multiuser"
Invoke-WebRequest 'https://codeload.github.com/linruowuyin/windows-rdp-skills/zip/HEAD' -OutFile $z
Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue
Expand-Archive $z $d -Force
New-Item -ItemType Directory -Force -Path (Split-Path $dst) | Out-Null
Move-Item (Get-ChildItem $d -Directory | Select-Object -First 1).FullName $dst
```

目标目录得事先不存在。`git clone` 和 `Move-Item` 都不覆盖已有目录。

升级用 `git -C <上面那条命令里的路径> pull`；zip 装的重新走一遍。

体检版在 `checkup\` 里，跟主 skill 一起 clone 就有了。只有想让它单独出现在技能列表里（比如只给别人体检、不装部署版），才拷成同级目录：

```powershell
Copy-Item "$env:USERPROFILE\.workbuddy\skills\windows-rdp-multiuser\checkup" `
          "$env:USERPROFILE\.workbuddy\skills\windows-rdp-checkup" -Recurse
```

## 用法

先体检，再部署。体检只读、不要管理员，症状码能直接对上部署版的修复动作。

| | 做什么 | 权限 | 入口 |
|---|---|---|---|
| **体检** | 能不能开第二个独立会话、缺什么、下一步做什么 | 普通用户 | `checkup\scripts\checkup.ps1` |
| **部署** | 开出第二个会话，物理会话留给脚本 | 管理员 | `scripts\deploy_rdpmulti.ps1` |
| **还原** | 回到最近一次部署前，保留提权通道 | 管理员 | `prepare_run.ps1 -Action restore` |
| **卸载** | 回到最早一次部署前，连提权通道一起注销 | 管理员 | `prepare_run.ps1 -Action uninstall` |

对 agent 说一句「配多用户远程桌面」就行。顺序是先破解并验证，通过了才问你要账号密码。补丁没打过校验就不建账号，免得建了用户又连不上。

成功了输出 `RESULT: PASS`，连接地址是 `mstsc` 加本机局域网 IP，端口 3389。

不想每次输地址，就让它一次配好。不改系统设置，也不要管理员：

```powershell
$env:RDP_PASSWORD='你的密码'; scripts\setup_clients.ps1
```

桌面上会多两个图标，双击就进，密码已经存进凭据管理器：

| 图标 | 给谁用 |
|---|---|
| `RDP-本机自连.rdp` | 不用第二台电脑。物理会话继续跑脚本，你从它连进第二个会话 |
| `RDP-局域网.rdp` | 另一台设备连进来（手机、平板、另一台电脑） |

本机自连走的是 `127.0.0.2`。`127.0.0.1` 会被 mstsc 当成「连自己」，直接拒绝，或者复用控制台会话；换成回送网段里另一个地址，系统就当它是另一台机器了。

## 不用 agent，双击装

仓库根目录有两个 cmd：

| 文件 | 作用 |
|---|---|
| `部署.cmd` | 问账号密码，然后拍快照、开远程桌面、打补丁，最后告诉你连哪个地址 |
| `撤销部署.cmd` | 菜单里选还原 / 彻底卸载 / 只撤补丁 |

双击后先弹 UAC，点「是」。之后不用管，跑完会列出连接信息。

不用联网。补丁点、PDB、安装器都在 `assets\` 里，社区 ini 也在仓库中。

之前用 agent 装过的机器，也能用 `撤销部署.cmd` 撤。

万一你机器的 `termsrv.dll` 版本特别新、本地找不到对应偏移，它会直说，不会装到一半没声。

## 撤销部署

删目录不会撤销部署。账号、多会话策略、防火墙规则、开机任务、提权通道都还在系统里，而清它们的脚本已经跟着目录一起没了。

```powershell
scripts\prepare_run.ps1 -Action restore     # 回到最近一次部署前，保留提权通道
scripts\prepare_run.ps1 -Action uninstall   # 回到最早一次部署前，连通道一起注销
```

两个命令只差回滚到哪个时点：

| | 用哪份快照 | 提权通道 | 运行时产物 | 什么时候用 |
|---|---|---|---|---|
| `restore` | 最近一次部署前 | 保留 | 保留 | 这轮试完想回起点，之后可能还要部署 |
| `uninstall` | 最早那份 | 注销 | 清空 | 这台机器不想再留任何痕迹 |

卸载要取最早那份快照。中间要是发生过「部署 → 半还原 → 再部署」，最近那份记的已经是前几轮的残留，拿它还原等于把残留当原状。这个坑实测遇到过：`fDenyTSConnections` 在最早那份里是 `1`（远程桌面本来关着），后两份记成了 `0`，因为部署先把它改成 0，快照就把 0 当成部署前的状态了。

结果可能是 `UNINSTALLED`（干净）或 `UNINSTALLED_PARTIAL`（有删不掉的项，日志里逐条列）。一份快照都找不到时给 `NO_SNAPSHOT`，系统不动。提权通道放在最后才注销，前面全靠它零点击跑完；删早了后面就得人工点 UAC。

还有个更轻的：`maintain.ps1 -Action remove-patch` 只注销开机任务、重启 TermService 清掉内存补丁，不碰注册表、不删账号、不动防火墙。它不是 `uninstall` 的简写。

确认撤干净了再删目录：

```powershell
Remove-Item "$env:USERPROFILE\.workbuddy\skills\windows-rdp-multiuser" -Recurse -Force
```

别反着来。

## 和 DesktopTwin 比

需求只是「同一台电脑、同一个账号，再多开一个桌面跑东西」的话，[batvbs/DesktopTwin](https://github.com/batvbs/DesktopTwin)（桌面分身，GPL-3.0）可能更合适。它更轻，也不绕授权。

| | 本 skill（内存补丁） | DesktopTwin（桌面分身） |
|---|---|---|
| 原理 | 给 `termsrv.dll` 打进程内存补丁，解除单会话限制 | `WTSEnableChildSessions` 开子会话，`MsRdpClient10.ConnectToChildSession` 把画面嵌进窗口 |
| 改系统文件 | 不改 | 不改 |
| 是否绕过限制 | **是**，可能与 Microsoft 授权条款冲突 | 否，只调用系统已有能力 |
| 从别的设备连进来 | 支持（标准 RDP） | 不支持，仅本机 localhost |
| 多用户同时登录 | 支持 | 不支持，仅当前用户 |
| 多显示器 | 支持 | 不支持，固定 1920×1080 |
| 会话持久化 | 支持（断开可重连，进程继续跑） | 不支持，断开即注销 |
| HDR / 音频 / USB / 打印机重定向 | 支持 | 不支持 |
| 画面 | 经 RDP 协议压缩，快速移动有块效应 | 直接映射，无损 |
| 输入延迟 | 人操作远程桌面时额外 1–3 ms | 接近 0 |
| 内存占用 | 约 50–100 MB（RDP 客户端与缓冲） | 约 10–20 MB |
| 帧率 | 受编码帧率限制（可配置） | 受子会话 DWM 刷新率限制，通常 60 fps |
| 权限隔离 | 完整用户隔离 | 同一用户，共享令牌 |
| 杀毒软件 | 可能报毒（DLL 注入 + 内存补丁） | 纯 API 调用，风险低 |
| 开机自动恢复 | 支持（SYSTEM 计划任务） | 需手动启动，每次要管理员 |
| Windows 更新影响 | 换了 dll 要重算偏移（开机任务自动做） | 不受影响 |
| 与 RDP Wrapper 的关系 | 可共存（补丁不碰 `ServiceDll`） | **互斥**：启动时检测 `ServiceDll` 是否被劫持，被劫持会报错退出 |

表里的画面、延迟、内存数据有一部分来自 [BetterGI #3409](https://github.com/babalae/better-genshin-impact/issues/3409) 的实测记录。那里还纠正了一个容易搞混的点：延迟差异只体现在人操作远程桌面的时候；跑在会话里的程序是用 `SendInput` 注入的，两种方案感觉一样。

想在本机多开一个桌面跑脚本、挂机，用 DesktopTwin。要从手机或另一台电脑连、要两个人同时用、要开机就自动可用，那只能用这个。

别两个都装。它们都在动「会话」这件事，同时生效会互相干扰。换方案之前先 `uninstall` 清干净。

> DesktopTwin 的信息来自它的 README 和 BetterGI #3409 的实测，截至 2026-12。本项目没用它的代码，只是拿来对照。

## 安全边界

- 密码只走环境变量。命令行、日志、快照里都没有
- 新建的账号只加进 Remote Desktop Users。要管理员权限得显式传 `-AsAdmin`
- 账号设成密码永不过期、账户永不过期。RDP 是拿来长期挂机的，密码到期后登录只会报「密码错误」，很容易以为账号被锁了。代价是这张凭证不会自己失效，不用了记得 `remove-user` 或 `uninstall`，光删目录不行
- 所有写操作之前都先拍快照，`restore.ps1` 能按快照退回去
- 主路径不改系统文件的签名和哈希

提权是怎么做的、通道为什么不算后门、密码怎么跨进程传，都在 [`references/elevation.md`](references/elevation.md)。

## 遇到问题

先跑体检，不用管理员：`checkup\scripts\checkup.ps1`，看 `RESULT` 和症状码。

已经部署过的机器出问题，跑 `scripts\self_heal.ps1 -Check`，能自动修就加 `-Fix`。

还不行就跑 `scripts\self_heal.ps1 -Report`，把生成的报告贴到 issue 里。

## 反馈

问题、建议、用法疑问都可以开 issue：`github.com/linruowuyin/windows-rdp-skills/issues`

贴 `scripts\self_heal.ps1 -Report` 的输出最省事，报告已去掉用户名、密码和计算机名。

代码改动欢迎提 PR：`github.com/linruowuyin/windows-rdp-skills/pulls`。由 agent 代为提交也可以，说清改了什么、为什么改就够了。

## 许可

本仓库**原创部分**禁止商业使用，也禁止任何形式的付费分享与售卖。

- **可以**：个人自用、学习、教学、研究、非营利项目；免费转载须保留版权与本许可声明
- **不可以**：以「搬运费 / 整理费 / 打包费 / 网盘会员费」等名义收费，或放进付费资源包、付费课程、会员群
- **不可以**：在闲鱼、淘宝、拼多多、转转、微店、小红书、抖音小店等平台收费出售、代拍、代下或「包安装」

商业使用或收费分发须事先取得作者书面授权。全文见 [`LICENSE`](LICENSE)。

`assets/` 与 `knowledge/` 是第三方产物，授权独立：

| 组件 | 许可 |
|---|---|
| rdpmulti v0.3.0 | MIT © 2026 31i45 |
| RDP Wrapper（sebaxakerhtc MOD） | Apache-2.0，派生自 stascorp/rdpwrap，署名 Stas'M 与 sebaxakerhtc |
| RDPWrap Offset Finder | MIT © 2024 bobo |

逐项来源、署名义务与许可全文见 [`THIRD-PARTY-NOTICES.md`](docs/THIRD-PARTY-NOTICES.md)。

> 多会话能力依赖第三方组件对 `termsrv.dll` 的运行时修改，可能与 Microsoft 授权条款冲突，仅建议在自有设备与自有授权范围内使用。

## 开发

```
scripts/        部署、还原、卸载、自愈、报告、仓库自检（纯 PowerShell 5.1）
references/     排障、命令速查、方案生态、提权原理（按需查，不占上下文）
assets/         rdpmulti、OffsetFinder、RDPW 安装器
knowledge/      社区 ini 缓存与自愈历史
licenses/       第三方许可全文
docs/           英文 README、贡献规范、第三方许可
checkup/        只读体检版，独立可装
SKILL.md        部署版入口（agent 读这个）
```

改完跑一遍和 CI 相同的检查：

```powershell
powershell -NoProfile -File scripts\check.ps1
```

查语法、PS1 编码、三处版本号、文档锚点与相对链接。规范见 [`CONTRIBUTING.md`](docs/CONTRIBUTING.md)。

不支持自动加载 skill 的宿主（Gemini CLI / OpenCode / Cline 等），把 `SKILL.md` 当系统提示喂给模型。走 `AGENTS.md` 的（Codex / Cursor）保留整个仓库即可。
