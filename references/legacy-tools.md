# 第三方工具知识点（功能已由脚本替代，知识保留）

早期版本随包附带批处理与 GUI 工具，现已删除，全部功能由 `scripts/` 下的 PowerShell 脚本实现。本文保留从这些工具提炼的操作知识与坑点，供排障与理解。

## 功能对照（原工具 → 现脚本）

| 原工具/功能 | 现实现 | 备注 |
|---|---|---|
| 喵喵.bat 1 新建用户加组 | `deploy_rdpmulti.ps1` / `deploy.ps1` / `maintain.ps1 -Action add-user` | 默认只加 Remote Desktop Users；需要管理员权限的账号才加 `-AsAdmin`，`PasswordNeverExpires` |
| 喵喵.bat 2 端口开关 | `maintain.ps1 -Action enable-rdp/disable-rdp` | 写 `fDenyTSConnections` |
| 喵喵.bat 3 家庭版装组策略 | `maintain.ps1 -Action install-gpedit` | dism 装 GroupPolicy 客户端包 |
| 喵喵.bat 4 打开 gpedit.msc | 直接运行 `gpedit.msc` | 组策略的三项设置已由注册表等效写入，通常无需打开 |
| 喵喵.bat 5 sfc 修复 | `maintain.ps1 -Action sfc` | 修"内部错误"，耗时久 |
| 喵喵.bat 6/7 显隐删用户 | `maintain.ps1 -Action hide-user/show-user/remove-user` | 隐藏即写 `SpecialAccounts\UserList=0` |
| 密码补丁.bat 永不过期 | `deploy.ps1` 已设 `PasswordNeverExpires` | 无需单独补丁 |
| 备用注册表 win10.reg | `maintain.ps1 -Action fix-termsrv` | 实为**恢复原版** `termsrv.dll`（回滚用），等价写法：DependOnService=RPCSS、Start=3、ServiceDll=`%SystemRoot%\System32\termsrv.dll` |
| 备用注册表 win11.reg | **不采纳，勿导** | 它把 ServiceDll 指向 `C:\WINDOWS\system32\superrdp.dll`，而自备工具包里**没有这个 dll**。直接导入会让 TermService 起不来、3389 全断，只能进控制台救。要用 SuperRDP 方案必须自备 dll |
| WindowsUpdateBlocker (Wub) | `maintain.ps1 -Action block-update/unblock-update` | Set-Service 禁用更新服务 + 策略 NoAutoUpdate |
| SimpleRemote.exe | `make_rdp.ps1` 生成标准 `.rdp` | 见下方「客户端选择」；.rdp 是系统格式，不依赖第三方 exe |

## 组策略三项与注册表等效

原教程要求在 gpedit.msc 里改三项，脚本直接写注册表，效果一致：

| 组策略项 | 注册表值 |
|---|---|
| 限制连接数量 = 10 | `HKLM\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services\MaxInstanceCount = 10` |
| 将用户限制到单独会话 → 禁用 | `...\fSingleSessionPerUser = 0` |
| 允许远程桌面 | `HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\fDenyTSConnections = 0` |

改完 `gpupdate /force` 或重启生效。

## 客户端选择（SimpleRemote 已可直接写入）

原包自带的 `SimpleRemote.exe` 是 **SimpleRemote 1.3.1，Apache-2.0 开源**（beckzhu/SimpleRemote，721 star，作者已在 README 首行标注「项目停滞」，最后提交停在 2019–2020）。连接数据存在 LiteDB 单文件库 `RemoteItems.db`，库密码默认值硬编码在程序内（`08817334c6451b95b0097de95d0bb953`；用户自定义则存 `MD5(密码, GB2312)` 小写 hex），LiteDB 4.1.4 与内置空库模板都以 Costura 资源内嵌在 exe 里。

也就是说：**配置不需要逆向，可以离线直接写**。`scripts/simpleremote_import.ps1` 从 exe 现场提取 LiteDB 与模板库后写库，已在 1.3.1 上实测通过（中文账号名、密码、`ip:port` 全部正确，GUI 正常显示并读回字段）。

```powershell
simpleremote_import.ps1 -Entries "本机-张三|zhangsan|Test@1234"
```

改这个库有四条铁律，都是实测踩出来的（脚本已内置，手工改库才需要照做）：

1. **`ExternalWindowWidth` / `ExternalWindowHeight` 在 C# 里是 `double`**。按整数写进库，程序在 `BsonMapper.DeserializeObject` 抛 `InvalidCastException`，**启动即崩、整个列表打不开**——不是这一条不显示，是全部打不开。
2. **写库脚本必须存成 UTF-8 带 BOM**。PS 5.1 读无 BOM 的 UTF-8 会按 GBK 解码，中文名入库变 `鏈満-寮犱笁`。
3. **程序运行时会独占库文件**，写入前必须完全退出（`simpleremote_import.ps1` 检测到进程会输出 `NEED_CLOSE`，不硬写）。
4. **数据目录探测顺序必须与程序一致**：`<exe目录>\Data` → `%AppData%\SimpleRemote` → `C:\ProgramData\SimpleRemote`，命中第一个含 `RemoteItems.db` 的即用，都没有才在 `Data` 下建。搞错会出现"写成功了但程序看不到"。

仍然不建议把它当唯一入口：停更 4 年、只跑 Windows、底层就是 mstsc ActiveX（没有额外协议能力）、库格式靠内嵌 LiteDB 4.x 维持。所以两条路并存——要连接列表就用它，要零依赖就双击 `.rdp`。

`make_rdp.ps1` 生成的是 mstsc 标准 `.rdp` 配置文件，Windows 原生支持，也能被主流第三方客户端直接导入：

```powershell
make_rdp.ps1 -HostIP 192.168.31.10 -Username rdpuser -WithLauncher
make_rdp.ps1 -Loopback -Username rdpuser            # 本机自连测试（127.0.0.2）
$env:RDP_PASSWORD='..'; make_rdp.ps1 -HostIP 192.168.31.10 -Username rdpuser -SaveCredential
```

`-SaveCredential` 把密码写进**当前用户**的凭据管理器（`TERMSRV/<主机>`，DPAPI 加密），不落明文文件；换用户或改密码后要重存。

| 客户端 | 类型 | 适合什么 | 取舍 |
|---|---|---|---|
| **SimpleRemote 1.3.1** | 随 skill 自带（`assets/SimpleRemote/`），Apache-2.0，停更 | 要连接列表、要标签页、账号密码存本地 | 4 年未更新，仅 Windows；配置可用 `simpleremote_import.ps1` 直接写 |
| **mstsc + .rdp** | 系统自带 | 一两个固定连接、要可脚本生成 | 无连接列表，多连接要多个 .rdp 文件 |
| **1Remote** | 开源，便携 | 多协议 RDP/SSH/VNC/SFTP 统一管、标签页、Alt+M 呼出、RDP 多屏 HiDPI | 功能多，界面比 SimpleRemote 重；可导入 mRemoteNG 配置 |
| **mRemoteNG** | 开源 | 老牌多协议管理器，配置可版本化 | 更新慢，HiDPI 支持一般 |
| **Windows App**（原 Microsoft Remote Desktop） | 微软官方免费 | 官方客户端，支持 RemoteApp、连接池 | 面向 Azure/AVD 场景重，纯局域网显笨 |
| **Royal TS / Devolutions RDM** | 商业 | 团队共享、审计、凭据集中 | 收费，个人用不上 |

个人自用最省事的组合：**SimpleRemote 管连接列表（`simpleremote_import.ps1` 直接把账号灌进去） + 需要给不装客户端的人就用 `make_rdp.ps1` 生成一条 `.rdp` 丢桌面**。

## 连接知识

- 远程用户连的是本机局域网 IP（`Get-NetIPAddress -AddressFamily IPv4` 查），不是 127.x。`127.0.0.2` 只是本机自连时绕开控制台会话的回送别名（范围 `127.0.0.2`–`127.255.255.254`），远端连不上。
- 系统自带 mstsc：家庭版先在 设置→系统→关于→高级系统设置→远程 勾选「允许远程协助」，再连本机 IP。
- RDP 不传递鼠标绝对位置 → 游戏视角无法用鼠标转动；远程会话下部分程序分辨率异常，优先本机登录。

## Windows 更新与 rdpwrap 的关系

- 关自动更新能减少 `termsrv.dll` 被替换、rdpwrap 失效的频率。
- 原 Wub v1.8（sordum.org）是当时的 GUI 工具，`/R` 参数可修复更新服务错误；现已用 `Set-Service` 脚本替代。
- 更彻底的第三方拦截工具（O&O ShutUp10++ 等）来源安全需自行判断，skill 不内置。

## 已知坑点

- 原 bat 用 `netstat 0.0.0.0:3389` 判断端口开关，关闭分支判定有瑕疵；现用 `Get-NetTCPConnection -LocalPort 3389 -State Listen` 准确判断。
- 破解报错 `Can't found SuperRDP.dll`/`RDPW.dll` → 多为杀毒误报隔离，去隔离区找回并把目录加白名单。
- `sfc /scannow` 与 `resolve_ini.ps1` 无冲突；系统文件损坏导致的"内部错误"先用 sfc，再用 resolve_ini 复核 ini。

