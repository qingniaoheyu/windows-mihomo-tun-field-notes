# 04 · mihomo TUN 可用配置要点

> 对应 `PIT-005` / `PIT-008` / `PIT-009` / `PIT-016` / `PIT-022` / `PIT-023`。

这篇只讲**让 TUN 在这台 Windows 上真正跑起来**必须改的东西，不是完整配置教程。

## 最小可用 TUN 段

```yaml
tun:
  enable: true
  stack: gvisor              # ← 关键。system 在本机完全不通
  device: <tun-device-name>
  auto-route: true
  auto-detect-interface: true
  strict-route: false
  disable-icmp-forwarding: true
  mtu: 1400
  dns-hijack:
    - any:53
  route-exclude-address:
    - 192.168.0.0/16          # 家庭内网，绝不能被代理
    - 100.64.0.0/10           # CGNAT / Tailscale
  # 不要写 route-address！
```

## 逐项说明（都是踩出来的）

### `stack: gvisor` —— 不是可选项

用 `system` 栈时：路由正确、网卡 Up、`Find-NetRoute` 也指向 TUN，
但**mihomo 日志一个字节都不增长**，所有流量失败。

**判定方法**（很重要，别只看 HTTP 状态码）：

```powershell
$before = (Get-Item <log>).Length
curl.exe -s -o NUL -m 8 https://www.baidu.com/
Start-Sleep 2
(Get-Item <log>).Length - $before
# = 0  → 包根本没进核心
# > 0  → 包进来了，问题在别处
```

换成 `gvisor` 后立刻有日志，国内流量恢复 200。

### 不要自定义 `route-address`

设置 `route-address: [0.0.0.0/1, 128.0.0.0/1]` 会让 `auto-route` 的聚合行为异常，
实测出现**只注入 `0.0.0.0/5`**（只覆盖 0–31.x）的情况，一半公网流量漏掉。

正确做法：删掉 `route-address`，让 auto-route 自己生成标准的一对：

```
0.0.0.0/1     → <tun gateway>
128.0.0.0/1   → <tun gateway>
```

### `route-exclude-address` 保持极简

排除项越多，地址空间被切得越碎。实测：

| 排除项数量 | 注入路由数 | 结果 |
|---|---|---|
| 2 条（192.168/16 + 100.64/10） | **24** | ✅ 稳定 |
| 7–9 条（加 10/8、172.16/12、224/4、239/8、fc00::/7…） | **38** | ❌ 间歇失败 |

只留两条就够。IPv6 如果不需要，直接在协议层不用它，而不是靠路由排除。

### `mtu` 别用默认 9000

mihomo 默认 MTU 是 9000，在家庭网络里会碎包。用 `1400` 或 `1500`。

### 已被移除的配置项

```yaml
global-client-fingerprint: chrome   # ❌ 1.19.34 已移除，会报错
```
改为在**每个 proxy** 上单独设 `client-fingerprint`。

## DNS 段（TUN 场景必须配好）

```yaml
dns:
  enable: true
  ipv6: false                        # 关掉，避免解析到被污染的 IPv6
  enhanced-mode: fake-ip
  fake-ip-range: 198.18.0.1/16
  fake-ip-filter:
    # —— 关键：代理节点域名必须解析成真实 IP ——
    - '+.<node-domain-suffix>'
    # —— 本地/局域网 ——
    - '+.lan'
    - '+.local'
  default-nameserver: [223.5.5.5, 119.29.29.29]
  nameserver: [223.5.5.5, 119.29.29.29]
  proxy-server-nameserver: [223.5.5.5, 119.29.29.29]
  direct-nameserver: [119.29.29.29, 223.5.5.5]
```

**为什么 `fake-ip-filter` 里一定要有节点域名**：否则节点域名被解析成 `198.18.x.x`，
核心去连一个假 IP，日志表现为：

```
dial tcp 198.18.0.4:37354: i/o timeout
```

这是**自环的另一种形态**（不是 `reject loopback`，是直接连假 IP）。

**但注意**：`fake-ip-filter` 只能解决"域名→假 IP"，**不能**解决"节点 IP 会漂移"
（见 [06](06-node-speed.md) 的 PIT-006）。

## GeoSite / GeoIP 的陷阱

### 现象

外国站点访问失败，日志是：

```
[TCP] ... --> www.example.com:443 doesn't match any rule using DIRECT
```

而手工加的 `DOMAIN-SUFFIX` 规则对同一个域名正常工作。

### 原因

启动日志里**没有**这一行：

```
Finished initial GeoSite rule CN => DIRECT, records: 107455
```

说明 GeoSite 没加载成功。没配 `geox-url` 时，核心会在启动时尝试下载 GeoSite；
如果此时代理还没可用，下载失败 → `GEOSITE,CN` / `GEOIP,CN` 规则无法编译 → 被跳过 →
匹配落到兜底或前面的 DIRECT 规则。

### 处理

**两件事都要做，但第二件才是可靠的**：

1. 把 `GeoSite.dat` / `geoip.metadb` 放到工作目录，配 `geox-url` 指向本地文件：
   ```yaml
   geodata-mode: true
   geo-auto-update: false
   geox-url:
     geoip: "file:///C:/<path>/geoip.metadb"
     geosite: "file:///C:/<path>/GeoSite.dat"
   ```
   （实测这一项**单独并不能稳定恢复**规则加载。）

2. **不要依赖 Geo 数据库保证正确性**。对手上真正要用的站点，写显式规则：
   ```yaml
   - DOMAIN-SUFFIX,example.com,PROXY
   - DOMAIN-KEYWORD,example,PROXY
   ```
   这样即使 GeoSite 挂了，关键站点仍然正确。

## 验证清单（改完配置按顺序跑）

```powershell
# 1) 配置语法
<core>.exe -t -d <workdir> -f <config>

# 2) 服务起来了吗
sc.exe query <svc> | Select-String STATE
Get-NetAdapter -Name '<tun>' | Select Status

# 3) 路由注入完整吗（期望 24 条左右，且能覆盖两端）
Get-NetRoute -AddressFamily IPv4 | Where-Object { $_.NextHop -eq '<tun gw>' } |
  Select-Object DestinationPrefix | Sort-Object DestinationPrefix

# 4) 私网有没有被误接管（必须 0 条）
(Get-NetRoute -AddressFamily IPv4 | Where-Object {
   $_.NextHop -eq '<tun gw>' -and $_.DestinationPrefix -match '^(192\.168\.|10\.|172\.1[6-9]\.|172\.2|172\.3)'
 }).Count

# 5) 流量真的进核心（字节增长，不是状态码）
$b=(Get-Item <log>).Length; curl.exe -s -o NUL -m 8 https://www.baidu.com/
Start-Sleep 2; (Get-Item <log>).Length - $b

# 6) 分流是否正确
grep '<测试域名>' <log>      # 看 'match <rule> using <group>'
```

## 一个容易被忽略的副作用

`dns-hijack: any:53` 会让**本机**的 DNS 查询也被 TUN 劫持，
于是本机绕过同机的 AdGuard（广告域名解析成 `198.18.x.x` 而不是 `0.0.0.0`）。
局域网其他设备仍正常走 AdGuard。

如果在意，可以把核心的 DNS 上游指向本机 AdGuard，或去掉 `dns-hijack`。