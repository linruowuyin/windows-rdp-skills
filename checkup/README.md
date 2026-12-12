# windows-rdp-checkup

Windows 远程桌面**只读体检**：判断本机能不能开多用户远程桌面、缺什么、下一步做什么。零权限、零改动，不写注册表、不启停服务。

这是主 skill「windows-rdp-multiuser」的配套 skill——先体检、再决定要不要部署。**用法、边界、症状码、安装方式全部在 [`SKILL.md`](SKILL.md)**，本文件不重复。

## 和其他东西的关系

| | checkup（本目录） | multiuser（根目录） |
|---|---|---|
| 权限 | 普通用户 | 管理员 |
| 改动 | 零（`-Report` 时写自己的 `logs/`） | 注册表 + 计划任务 |
| 含二进制 | 否，纯 PowerShell | 是（rdpmulti / RDPW 安装器） |
| 用途 | 体检、诊断、出报告 | 部署、修复、回滚 |

它跟着主仓库一起来，不用单独装。想让它在本机独立成为一个 skill，把本目录拷成同级的 `windows-rdp-checkup` 即可——见主 README 的「想单独装『只读体检』」一节。

## 许可

脚本为原创，适用仓库根 `LICENSE`（禁止商业使用与付费分发）。本 skill 不含任何第三方二进制。
