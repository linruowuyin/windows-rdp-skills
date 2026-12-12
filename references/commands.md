# PowerShell 命令速查

本机安全策略禁用 `reg.exe` / `sc.exe` / `curl.exe`，一律用 PowerShell cmdlet。正常操作走 `scripts/` 下的脚本，本文供排障时手动核对。

## 只读查询

```powershell
# 远程桌面开关（fDenyTSConnections：0=允许，1=拒绝）
(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server').fDenyTSConnections

# 3389 监听
Get-NetTCPConnection -LocalPort 3389 -State Listen

# 服务状态
Get-Service TermService

# 部署模式：ServiceDll 指向 rdpwrap 即兜底路径；否则看 rdpmulti 开机任务
(Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\TermService\Parameters').ServiceDll
Get-ScheduledTask -TaskName RdpMultiEnable -EA SilentlyContinue | Get-ScheduledTaskInfo

# 多会话策略
Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' -EA SilentlyContinue | Select MaxInstanceCount,fSingleSessionPerUser

# 本机 dll 版本与 SHA
# FileVersionRaw = 二进制版本（10.0.26100.9549），ini 按它索引
# ProductVersion = 资源串（10.0.26100.9949），只作参考
(Get-Item C:\Windows\System32\termsrv.dll).VersionInfo.FileVersionRaw
(Get-Item C:\Windows\System32\termsrv.dll).VersionInfo.ProductVersion
(Get-FileHash C:\Windows\System32\termsrv.dll -Algorithm SHA256).Hash

# rdpmulti 主路径状态
& '<skill>\assets\rdpmulti\rdpmulti.exe' check --plan 'C:\ProgramData\RdpMulti\plan.json'
```

## 写操作（脚本已封装，先看脚本）

| 操作 | 命令 |
|---|---|
| 主路径部署 | `deploy_rdpmulti.ps1 -Username <u>`（密码走 `$env:RDP_PASSWORD`） |
| 补丁丢失重放 | `maintain.ps1 -Action reapply-patch` |
| 只撤补丁（不动注册表/账号） | `maintain.ps1 -Action remove-patch` |
| 回到最近一次部署前 | `restore.ps1 -Force` |
| 彻底卸载（回到最早一次部署前） | `uninstall.ps1 -Force` |
| 兜底部署 | `deploy.ps1 -Username <u>` |
| 开关远程桌面 | `Set-ItemProperty <TS键> -Name fDenyTSConnections -Value 0 -Type DWord` |
| 建用户 | `New-LocalUser -Name <u> -Password (ConvertTo-SecureString <p> -AsPlainText -Force)` |
| 加组 | `Add-LocalGroupMember -Group 'Remote Desktop Users' -Member <u>` |
| 改服务启动类型 | `Set-Service -Name <svc> -StartupType Disabled` |
| 重启服务 | `Restart-Service TermService -Force` |
| ini 适配 | `scripts/resolve_ini.ps1`（含自动生成偏移） |
| 注册表增删 | `scripts/maintain.ps1 -Action reg-set/reg-delete/reg-get` |

写注册表前脚本自动做快照；手动操作请先备份对应键（`_snapshot.ps1` 的 `Save-RegSnapshot`）。

## 关 Windows 更新

`maintain.ps1 -Action block-update` 用 `Set-Service` 禁用 `wuauserv`/`bits`/`usosvc`/`waaSMedicSvc`；`unblock-update` 恢复。主路径下更新不再致命（开机任务会自动重算偏移），但兜底路径仍会因 dll 更换失效，所以按需关闭。

