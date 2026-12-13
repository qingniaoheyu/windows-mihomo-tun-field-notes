# 03 · 为什么「电脑当网关」在 Windows 上做不到

> 对应 `PIT-003` / `PIT-024`。这篇是给"想搞全屋零设置透明代理"的人看的结论篇。

## 想要的架构

```
[手机/电视/其他电脑]  默认网关 → 192.168.31.211（这台电脑）
                          ↓
                    [这台电脑] mihomo TUN 分流
                          ↓
                       路由器 → 互联网
```

路由器 DHCP 把网关指到电脑，其他设备**什么都不用设**就能翻墙。听起来很美。

## 实测结果：做不到

一旦在网卡上开启 IP 转发（让电脑能转发别人的包）：

```powershell
Set-NetIPInterface -InterfaceAlias '<nic>' -AddressFamily IPv4 `
  -Forwarding Enabled -PolicyStore ActiveStore
```

立刻出现两个致命后果：

### 后果 1：TUN 路由被清空

```
开转发前：NextHop = 198.18.0.2 的路由  24 条
开转发后：                              0 条
```

`Find-NetRoute` 不再把公网流量指向 TUN，所有流量回到物理网卡直连。

### 后果 2：TUN 网卡被系统禁用

```
Get-NetAdapter -Name '<tun device>'
  Status = Disabled
```

Windows 直接把 TUN 设备关了。此时：

- `baidu` 还能通（直连）；
- `google` / `youtube` 全部不通（代理链路没了）。

**关掉转发 → 重启服务 → 一切恢复。** 这说明不是配置错，是系统层面的互斥。

## 这是 Windows 平台限制

`IP Forwarding`（ICS/路由转发）与 Wintun 虚拟网卡在 Windows 上**互斥**。
社区里所有"Windows 当旁路由"的教程都绕不过这一点：

- [WSL#41652](https://github.com/Microsoft/WSL/issues/41652) 只讨论"关转发让 TUN 活"，
  没有讨论"开转发的同时让 TUN 活"；
- [clash-verge-rev#8117](https://github.com/clash-verge-rev/clash-verge-rev/issues/8117)、
  [#6380](https://github.com/clash-verge-rev/clash-verge-rev/issues/6380) 均为 **open**，
  没有给出方案；
- 真正能做的"浮动网关/自动回退"只在 **OpenWrt / 梅林改版固件** 上存在。

## 试过的所有绕法（全部失败）

| 尝试 | 结果 |
|---|---|
| 只开 IPv4 转发，IPv6 关 | TUN 仍被禁用 |
| 把 WSL 从 mirrored 改 nat 后再开转发 | TUN 仍被禁用（转发本身是触发器） |
| ICS 共享"勾选再取消"（[#819](https://github.com/clash-verge-rev/clash-verge-rev/issues/819) 的土办法） | 短暂清掉 `reject loopback`，但一开转发又坏 |
| 精简 `route-exclude-address` | 只能让 TUN 本身更稳，不能解锁转发 |
| 手动补 0.0.0.0/1 + 128.0.0.0/1 静态路由 | TUN 设备已 Disabled，路由无意义 |

**结论：在 Windows 上，"TUN 正常工作" 与 "能转发别人的流量" 不可兼得。**

## 那还能怎么做

### 方案 A：每台设备设一次代理（本方案采用）

```
手机 / 平板：WiFi → 代理 → 手动 → 192.168.31.211 : 7892
```

- 优点：稳定、零维护、电脑端不用开转发；
- 缺点：只代理 **TCP**（UDP 走不了，见 [10](10-ios-proxy.md)）；
- 实测：`curl -x http://<host>:7892 https://www.google.com/generate_204` → `204`。

### 方案 B：买/做一台 OpenWrt 软路由

把 mihomo（或 OpenClash / Nikki）跑在 OpenWrt 上，让它做旁路由或主路由。
这才是"全屋零设置"的正解。成本约 300–800 元。

### 方案 C：刷路由器固件

某些小米机型有第三方 OpenWrt 固件（如 RA80 有社区移植），但需要：
- UART 串口线；
- 手动刷 `rootfs` 分区；
- **有变砖风险**。

不建议在没有备用路由器的情况下尝试。

## 如果你还是想试（可复现的失败路径）

供后人验证"确实不行"，而不是听我一句话：

```powershell
# 前置：WSL 已是 nat，物理网卡转发 Disabled，TUN 正常（google 204）
1. 记录基线:  Get-NetRoute -AddressFamily IPv4 | Where NextHop -eq '198.18.0.2' | Measure
2. 开转发:    Set-NetIPInterface -InterfaceAlias '<nic>' -AddressFamily IPv4 -Forwarding Enabled -PolicyStore ActiveStore
3. 等 3 秒，观察:
   - (Get-NetAdapter '<tun>').Status        → 期望 Disabled
   - 上面的路由计数                          → 期望 0
   - curl google                            → 期望 000
4. 回滚:      关转发 + nssm restart <svc>
```

我在这台机器上跑了至少 4 轮，每轮结论一致。