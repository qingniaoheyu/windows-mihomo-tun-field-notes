# 06 · 机场节点速度、负载均衡与自动选点

> 对应 `PIT-006` / `PIT-017` / `PIT-018` / `PIT-019`。

## 先认清三个不同层次的"慢"

很多人把"网慢"当成一个问题，其实是四个叠加因素，**必须分开测**：

| 层次 | 测法 | 本机实测 |
|---|---|---|
| ① 宽带本身 | 8 线程并发下载国内 CDN | 171.8 Mbps（300 兆套餐） |
| ② **单连接限速** | 1 线程下载同一文件 | **23.2 Mbps** |
| ③ 机场节点带宽 | 经代理下载 15 MB | 每节点 0.3–3 Mbps |
| ④ 机场波动 | 同一节点多次测 | 0.9 → 28 Mbps 剧烈波动 |

**结论**：宽带没问题，单连接被运营商限到 22 Mbps，真正的瓶颈是**机场共享带宽**。

## ① 单连接限速（ISP 侧）

同一条宽带，不同并发数：

| 并发 | 总速度 | 每流 |
|---|---|---|
| 1 | 23.2 Mbps | 23.2 |
| 2 | 43.8 Mbps | 21.9 |
| 4 | 87.7 Mbps | 21.9 |
| 8 | 171.8 Mbps | 21.5 |

**每个 TCP 连接被精确限制在 ~22 Mbps。** 排除法：

```powershell
Get-NetQosPolicy                                     # 本机 QoS 策略数 = 0
# 路由器 QoS：小米 API /api/misystem/qos_info → status.on = 0（关闭）
# 停掉 TUN 后单连接仍是 23 Mbps → 与代理无关
```

剩下的可能只有光猫或运营商。**这是 per-flow policing，本地无解。**
对策：多线程传输（下载器、分段视频），代理**不能**提升单流上限。

## ② 机场节点带宽

测 38 个节点（每个下载 6–8 MB，按"实际字节/实际耗时"算，不用 `%{speed_download}`）：

```
🇸🇬 SG新加坡1  28.69 Mbps  ← 峰值高但极不稳定
🇨🇦 CA加拿大1   9.97
🇯🇵 JP日本10    7.01
🇦🇺 AU澳大利亚1  5.04
🇭🇰 HK香港8     2.01
...
🇭🇰 HK香港3/5/7, 🇯🇵 JP8/9, 🇸🇬 SG5, 🇷🇺 RU1/2, 🇹🇼 TW1   → 0（不可用）
```

### 关键教训：**延迟 ≠ 带宽**

曾遇到延迟排名与带宽排名**完全倒挂**：

| 节点 | 延迟 | 实际带宽 |
|---|---|---|
| HK香港4 | 432 ms | 0.78 Mbps |
| TW台湾1 | 1284 ms | 1.04 Mbps |

所以 `url-test`（只测延迟）选出的"最快节点"经常很慢。

### 测速必须用"真实字节数"

`curl -w '%{speed_download}'` 在超时/中断时会返回 `0`，导致**全部节点测出 0 Mbps** 的假象。
可靠做法：

```powershell
$tmp = "<temp file>"
$sw  = [Diagnostics.Stopwatch]::StartNew()
curl.exe -s -o $tmp -m 20 -x http://127.0.0.1:<port> `
  'https://speed.cloudflare.com/__down?bytes=8000000'
$sw.Stop()
$size = (Get-Item $tmp).Length
[Machine]::Round($size * 8 / $sw.Elapsed.TotalSeconds / 1MB, 2)
```

还要注意测速 URL 是否有效——曾用 302/403/404 的错误页测速，得出"0.04 Mbps"的
荒谬结论，误判成"宽带被限速"。**测速前先确认 HTTP 200。**

## ③ 节点 IP 会漂移（不要硬编码）

机场节点域名解析到轮换的 CDN 地址：

```
时间点 A: node.example.com -> 54.178.241.100
时间点 B: node.example.com -> 52.198.169.232    ← 变了
```

把 IP 写死进配置后，所有节点变成：

```
dial tcp <old-ip>:<port>: i/o timeout
```

**对策**：保留域名 + 把域名后缀放进 `dns.fake-ip-filter`（见 [04](04-mihomo-config.md)）。

## ④ 自动选点不可靠（mihomo 已知 bug）

社区 issue（均 open）：

- [mihomo#1758](https://github.com/MetaCubeX/mihomo/issues/1758) —
  **Url-test 当前节点不可用时无法切换到可用节点**
- [mihomo#2191](https://github.com/MetaCubeX/mihomo/issues/2191) —
  **重复触发健康检查但不能自动切换节点**
- [mihomo#3508](https://github.com/MetaCubeX/mihomo/issues/3508) —
  fallback 启动后不立即选择可用节点，要等一个 interval

实测确实遇到"组里当前节点已死，但 `now` 字段还停留在它上面"。

## 最终采用的三层机制

### 第 1 层：调优 `url-test`（快响应）

```yaml
- name: Auto
  type: url-test
  url: 'http://www.gstatic.com/generate_204'
  interval: 300          # 默认 86400 太长
  tolerance: 100         # 延迟差 >100ms 才切换，防抖动
  lazy: false            # 启动立即测一次
  timeout: 5000
  proxies: [ ...所有节点... ]
```

### 第 2 层：`load-balance` 叠加带宽（核心提速手段）

```yaml
- name: LB-RR
  type: load-balance
  strategy: round-robin       # 实测最优
  url: 'http://www.gstatic.com/generate_204'
  interval: 300
  lazy: false
  proxies: [ ...所有节点... ]
```

实测三种策略（8 线程并发）：

| 策略 | 速度 |
|---|---|
| **round-robin** | **15.5 – 18.5 Mbps** 🥇 |
| sticky-sessions | 8.2 Mbps |
| consistent-hashing | 7.9 Mbps |

单节点 3 Mbps → 负载均衡 18.5 Mbps，**约 6 倍**。

⚠️ **副作用**：round-robin 会把同一站点的不同连接打散到不同节点，
出口 IP 频繁变化。若某站点因此异常，改用 `sticky-sessions`。

### 第 3 层：每日实测吞吐量选点（绕过 bug）

不测延迟，**实测大文件吞吐**，胜出者写入 selector：

```
流程：
  1. 健康门禁：代理端口能过 generate_204，否则退出
  2. 拉取 /proxies，筛出全部 VLESS 节点
  3. 逐个切换到该节点 → 下载 6MB → 计算 Mbps
  4. 排序取 Top3
  5. 若第一名 < 0.3 Mbps → 回退到自动组，不强行切换
  6. 切到第一名 → 验证 generate_204 → 失败则回滚
```

脚本见 [`scripts/node-bench.ps1`](../scripts/node-bench.ps1)，
计划任务每天 04:00 执行。

## 关于"订阅速率"

机场一般有一个**总量配额**（本例 1200 GB）和若干**倍率节点**：

- `1 倍率` = 用 1 MB 计 1 MB
- `3 倍率` = 用 1 MB 计 3 MB（通常是"高质量"线路，但也可能更慢）

**选节点时看倍率**：优先 1 倍率，避开 3 倍率。
本机曾长时间挂在 `TW台湾1（3倍率）` 上——**又慢又费流量**，换成 1 倍率节点后
速度提升约 3 倍，流量消耗降到 1/3。

## 完整的测速脚本要点

如果你要复刻，注意这五个坑：

1. **别用 `%{speed_download}`** → 用实际文件字节 / 实际耗时；
2. **别用无效 URL 测速** → 先验证 HTTP 200；
3. **别只测一次** → 机场波动大，至少 3 次取均值/峰值；
4. **别只看延迟** → 延迟和带宽会倒挂；
5. **别忽略倍率** → 3 倍率节点可能又贵又慢。