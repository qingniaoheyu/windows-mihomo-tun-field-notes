# 07 · 进程生命周期：为什么必须用 NSSM 装服务

> 对应 `PIT-004`。这个坑浪费了大量时间，因为**它伪装成"配置问题"**。

## 现象

代理核心启动后：

- 日志正常打印，直到 `Tun adapter listening`、`provider started`；
- 大约 **2 秒后进程消失**；
- **没有任何错误**：没有 panic、没有 crash、Application 事件日志里没有 Application Error / WER；
- 日志停在启动中途，就像被"掐断"。

于是误以为是：
- 订阅拉取失败导致退出？（不是）
- 配置有错？（不是）
- 网卡创建失败？（不是）

## 根因：job object 连带终止

Windows 的 **Job Object** 会在父作业终止时杀掉整个进程树。
用下列任一方式启动核心，都符合"依赖调用者生命周期"：

| 启动方式 | 结果 |
|---|---|
| `Start-Process`（在脚本/工具调用里） | 调用结束 → 进程被杀 |
| 计划任务 + `Start-Process`（脚本内再派生） | 任务实例结束 → 子进程被杀 |
| WMI `Win32_Process.Create` | 同样被回收 |
| 直接 `Start-Process` 到 `mihomo.exe` | 同样 2 秒后消失 |

**关键识别特征**：日志**没有错误**，进程**没有崩溃记录**，就是"干净地没了"。

### 怎么区分"崩溃"和"被回收"

```powershell
# 崩溃会有痕迹：
Get-WinEvent -LogName Application -MaxEvents 50 |
  Where-Object { $_.ProviderName -match 'Application Error|Windows Error Reporting' }

# 被回收则一片空白：进程不存在、日志无 error、事件日志干净
Get-Process <core> -EA SilentlyContinue
Select-String -Path <log> -Pattern 'panic|fatal|error' -SimpleMatch | Select-Object -Last 5
```

## 尝试过的方案（前三个都不行）

| 方案 | 结果 |
|---|---|
| `Start-Process` | 2 秒后消失 |
| `schtasks` + PowerShell 包装 | 2 秒后消失 |
| WMI `Invoke-CimMethod Win32_Process.Create` | 2 秒后消失 |
| **`sc create` 直接注册** | `StartService FAILED 1053`（不是服务程序，不调用 `StartServiceCtrlDispatcher`） |
| **NSSM 包装** | ✅ **稳定运行** |

## 正确做法：NSSM

```powershell
$nssm = '<path to nssm.exe>'
$exe  = '<path to core.exe>'
$args = '-d <workdir> -f <config>'

& $nssm install <svc> $exe $args
& $nssm set <svc> DisplayName '<friendly name>'
& $nssm set <svc> Start SERVICE_AUTO_START
& $nssm set <svc> AppStdout '<log file>'
& $nssm set <svc> AppStderr '<err file>'
& $nssm set <svc> AppExit Default Restart     # 崩溃自动重启
& $nssm set <svc> AppRestartDelay 3000
& $nssm start <svc>
```

之后常用的运维命令：

```powershell
sc.exe query <svc>          # RUNNING / STOPPED / PAUSED
sc.exe qc <svc>             # START_TYPE: 2 AUTO_START
& $nssm restart <svc>       # 改完配置后重载
& $nssm set <svc> AppParameters '<new args>'   # 换配置文件
```

### 为什么 `sc create` 不行，NSSM 可以

- `sc create` 只是把 exe 当作服务镜像注册，SCM 期待它主动调用
  `StartServiceCtrlDispatcher`。普通程序不调用 → 启动超时 → **1053**。
- NSSM 是**服务包装器**：它自己是合法的服务程序，负责实现 SCM 协议，
  再把你的 exe 作为**普通子进程**拉起并管理（含重启、日志重定向、退出码处理）。

## 一个相关的坑：PAUSED 状态

NSSM 服务出现 `STATE: 7 PAUSED` 通常表示核心反复崩溃/退出超过阈值。
常见原因不是崩溃，而是**端口冲突**：

```
level=error msg="Start Mixed(http+socks) server error:
  listen tcp :7892: bind: Only one usage of each socket address ..."
level=error msg="Start TUN listening error:
  configure tun interface: Cannot create a file when that file already exists."
```

即有旧进程仍占着端口/TUN 设备。修复：

```powershell
& $nssm stop <svc>
Start-Sleep 2
Get-Process <core> -EA SilentlyContinue | Stop-Process -Force -EA SilentlyContinue
Start-Sleep 2
# 若 TUN 设备残留，禁用后重启
Get-NetAdapter | Where-Object { $_.InterfaceDescription -match 'Meta|Wintun' } |
  ForEach-Object { Disable-NetAdapter -Name $_.Name -Confirm:$false }
& $nssm start <svc>
```

## 服务化的额外收益

1. **开机自启**（`AUTO_START`），不用登录也有人跑；
2. **崩溃自动重启**（`AppExit Default Restart`）；
3. **日志落到文件**，便于事后分析；
4. **不受任何"会话/工具调用"影响**——这是本次最关键的价值：
   调试期间反复出现"我这边命令一结束，代理就死了"，
   服务化之后彻底消失。

## 附：验证进程是否真的稳定

```powershell
# 连续观察 60 秒，看 PID 是否变化
1..6 | ForEach-Object {
  (Get-Process <core> -EA SilentlyContinue).Id
  Start-Sleep 10
}
```

PID 恒定 = 稳定；PID 变化或为空 = 还在被回收/重启。