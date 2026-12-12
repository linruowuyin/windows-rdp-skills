# 提权：为什么需要点一次，之后为什么不用

> 从 README 拆出。这段讲的是机制，不影响使用；想知道「为什么要双击一次」「通道为什么不算后门」再看。


部署要写 `HKLM`、改服务启动类型、建本地账号，每一件都需要管理员令牌。Windows 的规则很硬：一个进程**要么已经持有管理员令牌，要么由用户在 UAC 上批准**。AI 会话默认是普通权限，而宿主（包括本工具自身）还会拦掉 AI 发起的提权调用——`Start-Process -Verb RunAs`、`ShellExecute runas`、`schtasks` 都被视作高危动作直接拒绝。

所以这里不是「绕过 UAC」，而是换用 Windows 自己提供的、**不需要 UAC 就能拿到管理员令牌**的执行入口：计划任务。

### 为什么 Highest 任务不弹 UAC

UAC 管的是**交互式启动进程**。计划任务不是交互式启动的——它由 Task Scheduler 服务（以 SYSTEM 运行）代启，令牌由服务直接分配，整个链路里没有「用户点击确认」这一环，所以没有提示框。这是计划任务的设计用途（系统自己的更新、维护任务全靠它），不是漏洞。

注册时四个参数决定了它的行为：

| 参数 | 值 | 为什么 |
|---|---|---|
| `RunLevel` | `Highest` | 要求计划服务分配**完整管理员令牌**，而不是受限令牌。这一项是整条链路的核心 |
| `UserId` | 当前用户 | 以你的身份运行而非 SYSTEM——DPAPI 密文只有本人能解，建出来的账号和文件也归属于你 |
| `LogonType` | `Interactive` | 不存储密码、不走 S4U，只在你已登录的会话里运行 |
| `MultipleInstances` | `IgnoreNew` | 并发触发时忽略新请求，避免两次部署互相踩快照 |

关键在这一对不对称上：**注册**这个任务需要管理员权限（那一次是你点 UAC 换来的），**启动**它不需要。`Start-ScheduledTask` 对普通用户是允许的，方案就成立在这里：

```
一次性（你）：双击 → UAC 批准 → 注册 Highest 任务 → 装完
之后（AI）  ：写 run.json → Start-ScheduledTask → 读 last_run.json
```

### 为什么它不等于留了个后门

任务的 Action 在注册那一刻就写死了，调用方无法指定：

```
powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden `
  -File "<skill>\scripts\elevated_run.ps1" -ConfigFile "C:\ProgramData\RdpMulti\run.json"
```

`-File` 指向固定脚本（没有 `-Command`、没有 `-EncodedCommand`），脚本只读固定路径的 `run.json`，而 `run.json` 的字段是闭合的：`action` / `username` / `maxSessions` / 加密后的密码。能通过这条通道执行的只有本 skill 定义的那几个动作——部署、建号、修复、还原、卸载。

这就是它和「用计划任务塞任意命令」那类真后门的分野：**作用域被收窄到一份白名单**，而不是一个通用提权接口。反过来说，如果你哪天看到某个工具的提权通道接受 `-Command` 或任意脚本路径，那才是后门。

随时可以撤：`elevate_channel.ps1 -Uninstall`（`prepare_run.ps1 -Action uninstall` 的最后一步会自动撤）。

### 密码怎么跨进程传过去

最容易犯的错是把密码放命令行——那样在进程列表里任何本地用户都看得到。这里全程不走命令行：

1. `prepare_run.ps1` 用 `ConvertFrom-SecureString` 把密码加密成 **DPAPI 密文**，写进 `run.json` 的 `passwordDpapi` 字段
2. `run.json` 的 ACL 去掉继承，只保留 `SYSTEM` / `Administrators` / 本人
3. 提权进程用 `ConvertTo-SecureString` 解密，明文只存在于内存
4. 任务开始执行的第一件事就是删掉 `run.json`

DPAPI 的密钥绑定当前用户账户，所以密文换个人也解不开。这也意味着**换成另一个管理员账户执行会明确报 `NEED_INPUT`**，而不是静默失败、或者建出一个密码不对的账号。

### 结果怎么回到 AI 手上

提权进程结束前写 `C:\ProgramData\RdpMulti\last_run.json`：`action`、`result`、`exitCode`、账号是否存在、是否在远程桌面组、3389 是否监听、日志路径。AI 读这一个文件就能接着汇报和决策，你不需要翻日志。

这里踩过一个坑，值得写下来：`last_run.json` 由管理员进程写入，ACL 给普通用户只有读权限，**AI 删不掉它**。触发前「先删旧结果」那一步会静默失败，紧接着就读到上一轮遗留的 `UNKNOWN`，两秒内返回，看着像本次失败。现在改成按文件里的 `at` 时间戳判断这条结果是否属于本次触发；删不掉就继续等，不会把旧结论当新结论。

### 四种提权模式

`prepare_run.ps1` 每次都会先判定处境，给出对应路径：

| 模式 | 判定条件 | 实际表现 |
|---|---|---|
| `DIRECT` | 当前已是管理员 | 不用写配置，直接跑脚本 |
| `CHANNEL` | `RdpMulti-Elevated` 已注册且 `RunLevel=Highest` | AI 直接触发，**零点击、不弹 UAC** |
| `ONE_CLICK` | 是管理员组成员、但通道没装 | 双击 `run-as-admin.cmd` 一次；若本机 `ConsentPromptBehaviorAdmin=0`，连 UAC 框都不弹 |
| `CREDENTIAL` | 不是管理员组成员 | 右键「以管理员身份运行」，需要输入管理员密码 |

通道没装、任务被删、启动权限没给到当前用户，这三种情况都会明确返回 `NO_CHANNEL` / `NEED_CLICK` 并说明要双击哪个文件——不会静默失败。
