# 02 · WSL mirrored + mihomo TUN 的自环黑洞

> **这是本次调试中最危险的一个坑：一旦踩中，整台机器（甚至整屋）断网。**
> 对应 `PIT-001` / `PIT-002`。

## 现象

开启 TUN（`auto-route: true`）后：

- 国内外网站**全部**打不开，`curl` 返回 `000`；
- mihomo 日志被这类行刷屏：

```
[TCP] dial DIRECT (match GeoMatch/cn) <host>:<port> --> <ip>:443
  error: reject loopback connection to: <ip>:443
[UDP] dial DIRECT <host>:x(mihomo.exe) --> 183.x.x.x:137
  error: reject loopback connection to: 183.x.x.x:137
```

- 不同运行里计数不同：见过 `120`、`371`、`509` 次。

注意关键词是 **`reject loopback connection`** —— 这是 mihomo **主动拒绝**，
不是超时，不是连接被墙。

## 根因

WSL 的 **mirrored 网络模式会打开物理网卡的 IP 转发**：

```powershell
Get-NetIPInterface -AddressFamily IPv4 |
  Select-Object InterfaceAlias, Forwarding, PolicyStore
# 以太网:  Forwarding = Enabled,  PolicyStore = (空)   ← 只存在于 ActiveStore
```

转发一开，mihomo **自己发出的**出站连接会被路由表送回**它自己的 TUN 设备**，
核心识别为"回环连接"，直接拒绝。于是：

```
应用 → TUN → mihomo 出站 → 又被送回 TUN → reject → 黑洞
```

这不是配置写错，是 **WSL mirrored 与 TUN 的结构性冲突**。

## 判定方法

三个独立证据即可确认：

```powershell
# 1) 转发确实开着（且只在 ActiveStore）
Get-NetIPInterface -AddressFamily IPv4 | Select InterfaceAlias,Forwarding
Get-NetIPInterface -AddressFamily IPv6 | Select InterfaceAlias,Forwarding

# 2) mirrored 网络确实存在
Get-HnsNetwork | Where-Object { $_.Type -eq 'Mirrored' } |
  Select-Object Name,Type,State

# 3) 日志计数（不要只看 tail，要计数）
(Select-String -Path <mihomo log> -Pattern 'reject loopback' -SimpleMatch).Count
```

**对照实验（最有力的证明）**：其他条件全不变，只关转发，再测：

```
关转发前：reject loopback = 120/371，全断
关转发后：reject loopback = 0，google 204、baidu 200
```

## 修复

### 立即修复（两条命令）

```powershell
Set-NetIPInterface -InterfaceAlias '<物理网卡名>' `
  -AddressFamily IPv4 -Forwarding Disabled -PolicyStore ActiveStore
Set-NetIPInterface -InterfaceAlias '<物理网卡名>' `
  -AddressFamily IPv6 -Forwarding Disabled -PolicyStore ActiveStore
```

⚠️ **必须两个地址族都关**。只关 IPv4，IPv6 会继续自环（见下节）。

### 根治（换 WSL 到 NAT 模式）

关转发只是压制症状。真正干净的做法是让 WSL 不要碰物理网卡转发：

```ini
# %USERPROFILE%\.wslconfig
[wsl2]
networkingMode=nat      # 不要用 mirrored
```

然后 `wsl --shutdown` 重启。NAT 模式下：

- WSL 有自己的 172.x 地址，不会去开宿主机的转发；
- mihomo 的 TUN **不会**被镜像进 WSL（`ip route` 里没有 `198.18.0.2` 条目）；
- 代价是 WSL 服务不再自动共享宿主机 IP，需要用 portproxy（见 [09](09-services.md)）。

## 为什么只关 IPv4 不够

`Forwarding` 是**按地址族独立**的。mirrored 模式会同时打开 IPv4 和 IPv6。
只关 IPv4 后，日志会变成这样：

```
[UDP] dial DIRECT <host>:x(mihomo.exe) --> [240e:xxx:xxx::1]:34487
  error: reject loopback connection
```

方括号 `[...]` 就是 IPv6 字面量。此时仍会断网，只是自环的流量换成了 IPv6。

分类统计可以快速确认：

```powershell
$rl = Select-String -Path <log> -Pattern 'reject loopback' | ForEach-Object { $_.Line }
($rl | Where-Object { $_ -match '\[[0-9a-f]{1,4}:' }).Count   # IPv6 自环
($rl | Where-Object { $_ -match '\d+\.\d+\.\d+\.\d+:' -and $_ -notmatch '\[' }).Count  # IPv4 自环
```

## 社区佐证

这个坑有官方 issue，而且现象完全一致：

- [microsoft/WSL#41652 — Mirrored mode physical-interface forwarding causes Windows TUN egress self-reentry](https://github.com/Microsoft/WSL/issues/41652)
  - 正文给出的对比表与我们实测**逐项吻合**：
    `IPv4 Forwarding = Enabled → 无法联网 + reject loopback`；
    `Disabled → HTTP 200、Google 204`。
  - issue 的"步骤 6/7"就是这个对照实验。
- [clash-verge-rev#8117 — Windows：WLAN 启用 IPv4 Forwarding 时 TUN 出站自回环](https://github.com/clash-verge-rev/clash-verge-rev/issues/8117)
  - 报告者连 `stack: gVisor` 和 `mtu: 1500` 都一样，是同一个问题。

**重要**：这两个 issue 至今 **open**，社区**没有**给出"既开转发又让 TUN 工作"的方案。
别指望有捷径。

## 一句话总结

> mirrored 模式 = 打开转发 = TUN 自环 = 全断。
> 要么关转发，要么把 WSL 换成 nat。