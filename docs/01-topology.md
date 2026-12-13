# 01 · 环境与网络拓扑

## 硬件与系统

| 项 | 值 |
|---|---|
| 主机 | 迷你主机（i5-8265U / 16 GB / Windows 11 IoT 26100） |
| 有线网卡 | Intel I219-LM，1 Gbps，唯一出口（WiFi 已禁用） |
| 光猫 | SK-D847N，`192.168.1.1`，负责 PPPoE + NAT |
| 路由器 | Xiaomi AX3000 / 硬件 RA80，`192.168.31.1`，固件 1.0.46 |
| 线路 | 中国移动，AS9808，CGNAT（`100.64.0.0/10`），无可用公网 IPv6 |
| 虚拟化 | WSL2 Ubuntu 24.04；Hyper-V 平台组件存在；Tailscale；Docker（WSL 内） |

## 拓扑

```
互联网
  │
[光猫 SK-D847N] 192.168.1.1        ← 第一层 NAT
  │
[Xiaomi AX3000] 192.168.31.1       ← 第二层 NAT（双层 NAT）
  │  DHCP: 网关 192.168.31.1 / DNS 192.168.31.211 + 223.5.5.5
  ├── [Windows 小主机] 192.168.31.211（静态 IP）
  │     ├─ AdGuard Home       0.0.0.0:53 / :3000
  │     ├─ mihomo（NSSM 服务） TUN: Mihomo  198.18.0.1/30  mixed-port: 7892
  │     └─ portproxy（Windows）：把 WSL 服务映射到局域网
  ├── [WSL2] NAT 模式 172.25.x.x
  │     ├─ IPTV 聚合器 8090 · 央视频 8770 · 浙江广电 8095
  │     ├─ Immich 2283（docker）
  │     └─ HomeAssistant（docker）
  └── 手机 / 平板 / 电视 / 智能家居（约 29 台在线）
```

## 为什么是双层 NAT

光猫已经拨号并做 NAT，小米路由又做了一层 NAT。后果：

- 无法从公网直接访问任何内网服务（没有端口映射，也不需要）；
- 公网出口 IP 是运营商的 CGNAT 地址；
- 电脑想当网关时，上面还有两层 NAT，排障链路变长。

对本次目标（内网透明代理）没有影响，但**不要**假设自己有公网 IP。

## 设备分类（决定谁该走代理）

家用网络里 29 台在线设备，真正需要翻墙的只有 5 台左右：

| 类别 | 数量 | 是否应走代理 |
|---|---|---|
| 手机 / 平板 / 电脑 | ~5 | ✅ 是 |
| **智能家居**（灯、空调、风扇、时钟、传感器） | ~21 | ❌ **绝对不要** |
| 摄像头 / 智慧屏 | 2 | ❌ 否（国内服务） |

**智能家居千万别走代理**：它们连的是国内小米/美的/海尔的云端，
一旦被送到国外节点，米家 App 会连不上设备，灯和空调直接失控。
本方案通过 `route-exclude-address` 排除 `192.168.0.0/16`，保证了这一点。

## 关键前提（后续所有结论依赖这几条）

1. 电脑使用**静态 IP** `192.168.31.211`，因为它是 DNS 服务器和代理端口提供者。
2. 路由器 DHCP 下发 `dns1 = 192.168.31.211`，实现整屋 DNS 过滤。
3. 物理网卡 Forwarding 必须保持 **Disabled**（见 [02](02-wsl-tun-conflict.md)）。
4. WSL 必须是 **nat** 模式（见 [09](09-services.md)）。

## 排查入口

```powershell
# 出口链路
Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Select NextHop,InterfaceAlias,RouteMetric
Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -like '192.168.*' }

# 谁在这个网段
# 小米路由 API（需先登录拿 token）
# GET /cgi-bin/luci/;stok=<token>/api/misystem/devicelist
```

> 路由器的登录接口是 `POST /cgi-bin/luci/api/xqsystem/login`，
> body 为 `username=admin&password=***&logtype=2`，返回 `token`，
> 之后所有 API 都要带 `/;stok=<token>/` 前缀。token 会过期（约几分钟）。