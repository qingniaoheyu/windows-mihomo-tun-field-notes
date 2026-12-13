# 10 · iOS 的 WiFi 代理为什么形同虚设

> 对应 `PIT-020` / `PIT-021`。这篇解释"同一个代理，安卓正常、iPhone 很慢"。

## 现象

同一个局域网、同一个 HTTP 代理（`<host-ip>:7892`）：

- 安卓手机：正常翻墙，YouTube 可用；
- **iPhone：非常慢**，部分应用直接不可用。

## 诊断：先看流量到底来没来

从代理核心的日志里按设备 IP 统计：

```powershell
$log = '<mihomo log>'
$ip  = '192.168.31.xxx'      # iPhone 的地址

$lines = Get-Content $log -Tail 3000 | Select-String -Pattern $ip
"total = $($lines.Count)"
"TCP   = $(($lines | Where-Object { $_ -match '\[TCP\]' }).Count)"
"UDP   = $(($lines | Where-Object { $_ -match '\[UDP\]' }).Count)"

# 走代理 vs 直连
"proxied = $(($lines | Where-Object { $_ -match 'using .*' -and $_ -notmatch 'using DIRECT' }).Count)"
"direct  = $(($lines | Where-Object { $_ -match 'using DIRECT' }).Count)"

# 访问了哪些目标
$lines | ForEach-Object { if ($_ -match '-->\s*([^:\s]+)') { $Matches[1] } } |
  Group-Object | Sort-Object Count -Descending | Select-Object -First 10 Count,Name
```

### 实测结果（iPhone）

```
total   = 327
TCP     = 327
UDP     = 0        ← 关键
proxied = 0        ← 关键
direct  = 310
错误    = 32
```

目标 Top：

```
51  szextshort.weixin.qq.com
16  doh.pub
16  grs.dbankcloud.eu
16  grs.platform.dbankcloud.ru
14  dns.alidns.com
13  m5-x.amap.com
```

**两个决定性事实**：

1. **UDP = 0** → 手机的 UDP 流量根本没发到代理（WiFi 代理只作用于 TCP）；
2. **proxied = 0** → 连 TCP 也没真正"走代理去境外"，全是直连。

## 原因一：HTTP 代理只管 TCP

WiFi 设置里填的是 **HTTP 代理**。它通过 `CONNECT` 隧道转发 TCP。
**UDP 无法被 HTTP 代理承载**（CONNECT 没有 UDP 语义）。

受影响的典型场景：

| 场景 | 协议 | 是否被代理 |
|---|---|---|
| 网页浏览 | TCP/443 | ✅ |
| **YouTube App 视频** | 优先 **QUIC / UDP 443** | ❌ |
| WebRTC 远程会话 | UDP | ❌ |
| 游戏联机 | UDP | ❌ |
| DNS（若用加密 DNS） | DoH 走 TCP/443 / DoQ 走 UDP | 视情况 |

所以会出现"**网页版 YouTube 能用，App 里不行**"这种奇怪现象。
App 先试 QUIC（UDP），失败后可能回退 TCP——能回退就慢，不能回退就报错。

## 原因二：iOS 对代理的应用是"挑着来"

iOS 的 WiFi HTTP 代理**不是全局透明**：

- 系统级的部分请求（尤其 captive portal 探测、部分系统服务）不遵循；
- 很多 App 自己实现网络栈，不读取系统代理设置。

## 原因三：加密 DNS 绕过整个代理链路

日志里 iPhone 在密集访问：

```
doh.pub                   ← 腾讯 DoH
dns.alidns.com            ← 阿里 DoH
```

iOS 的"加密 DNS"（DoH/DoT）在**应用层**直接发请求，绕过了系统代理的解析路径。
结果：

- 你期望的 DNS 过滤/分流对它无效；
- 某些域名解析失败（日志里的 `dns resolve failed: couldn't find ip`）导致卡顿。

实测 32 条错误里，大量是：

```
dial DIRECT <iphone> --> grs.platform.dbankcloud.ru:443
  error: dns resolve failed: couldn't find ip
[TCP] dial DIRECT <iphone> --> grs.dbankcloud.eu:443
  error: dns resolve failed
```

这些都是**国内应用的域名**，本该直连，却因为解析失败反复重试 → 用户感受为"很慢"。

## 安卓为什么正常

- 安卓应用对系统代理的遵循度更高；
- 安卓的私有 DNS 可以关闭，DoH 没那么强势；
- 部分国产 ROM 的 WiFi 代理实现更"全局"。

## 结论与对策

### 结论

**WiFi 里的 HTTP 代理，在 iOS 上只能算"聊胜于无"。**
不要指望它做到完整翻墙。

### 对策（按可用性排序）

| 方案 | 效果 | 说明 |
|---|---|---|
| **装带 TUN 的客户端** | ✅ 完整 | 走虚拟网卡，TCP/UDP 全接管 |
| 关掉 iOS 的"加密 DNS"/限制 IP 地址追踪 | ⚠️ 部分改善 | 让解析回到可控路径，减少解析失败 |
| 接受"只能网页" | ⚠️ 降级 | 网页能用，App 看运气 |
| 用 SOCKS5 而非 HTTP | ⚠️ 有限 | iOS WiFi 代理通常只提供 HTTP 选项 |

### 关于 SOCKS5 + UDP

即便代理端同时监听 SOCKS5 并支持 `UDP ASSOCIATE`，也需要**客户端主动使用 SOCKS**。
iOS 的 WiFi 设置里没有 SOCKS 选项（只有 HTTP），所以这条路走不通。

### 如果一定要用 WiFi 代理（临时方案）

把代理开成 `mixed-port`（HTTP + SOCKS 同端口），至少让遵循 HTTP 代理的应用工作。
同时确认代理监听在 `0.0.0.0` 或 `::`，而不是 `127.0.0.1`：

```powershell
Get-NetTCPConnection -LocalPort <port> -State Listen |
  Select-Object LocalAddress,LocalPort
# 期望：:: 或 0.0.0.0
```

并且防火墙放行该端口：

```powershell
New-NetFirewallRule -DisplayName '<name>-TCP' -Direction Inbound -Action Allow `
  -Protocol TCP -LocalPort <port> -Profile Any
New-NetFirewallRule -DisplayName '<name>-UDP' -Direction Inbound -Action Allow `
  -Protocol UDP -LocalPort <port> -Profile Any
```

> 顺带一个坑：如果该程序同时存在 **Block** 规则的防火墙条目（常见于首次运行时
> 在"Windows 安全中心"里点了"取消"），它会覆盖 Allow 规则。
> 检查并删除：
> ```powershell
> Get-NetFirewallRule -DisplayName '<program name>' |
>   Where-Object { $_.Action -eq 'Block' } | Remove-NetFirewallRule
> ```

## 一句话总结

> HTTP 代理 = 只代理 TCP。
> iOS = 代理还不完全听你的。
> 想在 iOS 上完整翻墙，**装客户端跑 TUN 是唯一靠谱的路**。