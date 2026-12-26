# Windows 上 mihomo TUN + WSL 旁路由：实战踩坑全记录

> 一台 Windows 11 小主机，想同时做到「全屋透明代理」「局域网服务可用」「AI 远程会话不断线」，
> 结果踩了 31 个坑。这里把每个坑的**现象、根因、判定方法、修复方案、社区佐证**全部记录下来。
>
> 本库同时面向两类读者：
> - **人类**：按 `docs/` 目录顺序读，每篇都有现象→根因→修复。
> - **AI/Agent**：直接读 [`knowledge/index.yaml`](knowledge/index.yaml) 与 [`AGENTS.md`](AGENTS.md)，
>   里面是结构化、带唯一 ID 的事实记录，可按 `symptom` / `root_cause` / `stack` 检索。

---

## 一句话结论（TL;DR）

| 你想做的事 | Windows 上能不能 | 结论 |
|---|---|---|
| 本机全应用透明代理（TUN） | ✅ 能 | 但必须 `stack: gvisor` + 关物理网卡转发 |
| 电脑当网关，全屋零设置透明代理 | ❌ **不能** | 开 IP 转发会禁用 TUN 网卡 / 触发自环，无解 |
| WSL 里的服务给局域网访问 | ✅ 能 | 必须 WSL **NAT 模式 + portproxy**，不能 mirrored |
| DSH / AI 客户端走代理时不断线 | ✅ 能 | 必须把 `PROCESS-NAME` 规则放在**所有域名规则之前** |
| 手机 WiFi 代理翻墙 | ⚠️ 部分 | HTTP 代理只代理 TCP，UDP（QUIC/WebRTC）全丢；iOS 尤其残 |

---

## 目录

### 环境与总览
- [01 · 环境与网络拓扑](docs/01-topology.md)

### 核心冲突（最重要的三篇）
- [02 · WSL mirrored + mihomo TUN 的自环黑洞](docs/02-wsl-tun-conflict.md) ← 最容易把全屋搞断网
- [03 · 为什么「电脑当网关」在 Windows 上做不到](docs/03-full-home-gateway.md)
- [05 · 代理一开，AI 客户端就掉线（规则顺序的坑）](docs/05-dsh-direct-rules.md) ← 最隐蔽

### 配置与调优
- [04 · mihomo TUN 可用配置要点](docs/04-mihomo-config.md)
- [06 · 机场节点速度、负载均衡与自动选点](docs/06-node-speed.md)
- [07 · 进程生命周期：为什么必须用 NSSM 装服务](docs/07-process-lifecycle.md)

### 服务暴露与客户端
- [08 · 编码陷阱（PowerShell 5.1 / 中文 / UTF-8）](docs/08-encoding.md)
- [09 · 把 WSL 服务暴露给局域网](docs/09-services.md)
- [10 · iOS 的 WiFi 代理为什么形同虚设](docs/10-ios-proxy.md)
- [11 · Android 全局代理劫持 127.0.0.1：应用「服务器启动失败」](docs/11-android-loopback-proxy-hijack.md) ← 反直觉

### 可直接用的资产
- [`knowledge/index.yaml`](knowledge/index.yaml) — 全部 35 个坑的机器可读索引（AI 入口）
- [`knowledge/pitfalls.yaml`](knowledge/pitfalls.yaml) — 每个坑的结构化档案
- [`configs/mihomo.config.example.yaml`](configs/mihomo.config.example.yaml) — 脱敏的可用配置
- [`scripts/`](scripts/) — 测速、portproxy 自动更新、断网守护脚本

---

## 六个最值钱的教训

### 1. 规则顺序决定生死
```yaml
rules:
  # ✅ 进程级直连必须第一优先，否则被域名规则抢走
  - PROCESS-NAME,MyApp.exe,DIRECT
  # ❌ 写在这里的 DOMAIN-KEYWORD 会劫持该应用的所有流量
  - DOMAIN-KEYWORD,somekeyword,PROXY
```
一个 `DOMAIN-KEYWORD,deepseek,PROXY` 把国内 CDN 上的大模型 API 送进了国外慢节点，
API 延迟从 `0.09s` 变 `1.29s`，表现就是"模型找不到、频繁重试"。

### 2. WSL mirrored 和 TUN 不能共存
mirrored 模式会把物理网卡的 IP 转发打开，TUN 的出站流量被自己的路由送回 TUN，
日志刷 `reject loopback connection`，**全机断网**。
这不是配置错，是架构冲突（见 [microsoft/WSL#41652](https://github.com/Microsoft/WSL/issues/41652)）。

### 3. Windows 不适合当旁路由
开 `IP Forwarding` 后：TUN 路由被清空、TUN 网卡被置为 `Disabled`。
想要"全屋零设置"只有 OpenWrt/软路由。

### 4. 进程必须脱离父进程树
`Start-Process` / 计划任务派生的子进程会随任务结束被回收，
表现为"启动 2 秒后就消失"。用 **NSSM 装成 Windows 服务**才稳定。

### 5. 代理只代理 TCP
HTTP/SOCKS 代理不转发 UDP。YouTube 的 QUIC、WebRTC 打洞、游戏联机全部绕过代理直连。
手机要完整翻墙必须装客户端跑 TUN，不能靠 WiFi 设置里的代理。


### 6. 同机 DNS 服务器 + fake-ip = 整屋断网
TUN 的 `dns-hijack: any:53` 会劫持**同机 DNS 服务器自己的上游查询**，
`fake-ip` 模式把这些查询回答成 `198.18.x.x`，DNS 服务器缓存后下发给所有设备，
于是**没配代理的设备全部上不了网**，而配了代理的看起来正常。
改用 `enhanced-mode: redir-host` 即可（详见 [docs/04](docs/04-mihomo-config.md)）。

---

## 已验证的最终可用架构

```
[光猫 SK-D847N] 192.168.1.1
      │ PPPoE + NAT（双层 NAT）
[Xiaomi AX3000/RA80] 192.168.31.1
      │ DHCP: DNS = 192.168.31.211 (AdGuard)
      ├── [Windows 小主机] 192.168.31.211
      │     ├── AdGuard Home  0.0.0.0:53 / :3000
      │     ├── mihomo (NSSM 服务) TUN + mixed-port 7892
      │     └── portproxy: 18090→WSL:8090  18770→WSL:8770  18095→WSL:8095  2284→WSL:2283
      ├── [WSL2 Ubuntu] NAT 模式 172.25.x.x
      │     └── IPTV 8090/8770/8095 · Immich 2283 · HomeAssistant
      └── [手机/平板] 手动 HTTP 代理 192.168.31.211:7892
```

关键约束（缺一不可）：
1. 物理网卡 `IPv4/IPv6 Forwarding = Disabled`（否则 TUN 自环）
2. WSL `networkingMode=nat`（否则 TUN 网卡进 WSL，服务暴露失效）
3. mihomo `tun.stack: gvisor` + `route-exclude-address` 只留最小集合
4. `PROCESS-NAME` 直连规则排在 `rules` 最前面

---

## 复现这套环境需要的东西

| 组件 | 版本/说明 |
|---|---|
| Windows | 11 (26100 及以上)，管理员权限 |
| mihomo | v1.19.34 (`with_gvisor`)，官方 release |
| NSSM | 2.24+，把 mihomo 装成服务 |
| WSL2 | 3.0+，`networkingMode=nat` |
| AdGuard Home | v1.0.2，原生 Windows 运行 |
| PowerShell | 5.1（注意 UTF-8 陷阱，见 docs/08） |

---

## 免责与边界

- 所有配置、脚本均已**脱敏**：不含节点地址、UUID、订阅链接、账号密码。
- 文中结论基于**单一物理环境**（中国移动家宽 + 小米路由 + Intel 网卡 + WSL2）；
  不同硬件/固件版本可能有差异，请以自己机器的实测为准。
- 涉及代理的行为请遵守当地法律法规。

---

## 引用与致谢

这些社区记录直接帮助了定位，问题不是我一个人遇到的：

- [microsoft/WSL#41652 — Mirrored mode physical-interface forwarding causes Windows TUN egress self-reentry](https://github.com/Microsoft/WSL/issues/41652)
- [clash-verge-rev#8117 — Windows：WLAN 启用 IPv4 Forwarding 时 TUN 出站自回环](https://github.com/clash-verge-rev/clash-verge-rev/issues/8117)
- [clash-verge-rev#6380 — TUN 模式使用一段时间后没有网络](https://github.com/clash-verge-rev/clash-verge-rev/issues/6380)
- [MetaCubeX/mihomo#1758 — Url-test 当前节点不可用时无法切换](https://github.com/MetaCubeX/mihomo/issues/1758)
- [MetaCubeX/mihomo#2191 — 重复触发健康检查但不能自动切换节点](https://github.com/MetaCubeX/mihomo/issues/2191)
- [MetaCubeX/mihomo#3101 — 并发请求容易出现"网络瘫痪"](https://github.com/MetaCubeX/mihomo/issues/3101)
- [crypt0nX/openwrt-xiaomi-ax3000 — RA80 第三方固件（有变砖风险，未采用）](https://github.com/crypt0nX/openwrt-xiaomi-ax3000)

---

## 许可

MIT。随便用，出问题别找我。