# 09 · 把 WSL 服务暴露给局域网

> 对应 `PIT-010` / `PIT-011` / `PIT-012` / `PIT-013`。
> 这是本次调试中反复最多次的一块：服务**时通时断**，每次都像"随机故障"。

## 需求

WSL 里跑着一批服务（IPTV 聚合器、Immich、HomeAssistant），
需要让**局域网里的电视/手机**访问它们。

## 两条路线

| 路线 | WSL 模式 | 服务暴露方式 | 结论 |
|---|---|---|---|
| A | `mirrored` | 自动共享宿主机 IP | ❌ **不可用**（与 TUN 冲突） |
| B | `nat` | portproxy 转发 | ✅ **采用** |

## 路线 A 为什么不可用

mirrored 模式下 WSL 服务天然出现在宿主机的 `127.0.0.1`、`<host-ip>` 上，看起来最省事。
**但一旦启用 mihomo TUN，这个映射会在大约 10 秒内被破坏。**

### 故障演变（实测）

```
try 1 : IPTV=200
try 2 : IPTV=200
try 3 : IPTV=000   ← 从这里开始永久失败
...
try 12: IPTV=000
```

一旦坏掉就**不会自愈**。此时：

```powershell
# WSL 内部完全正常
wsl -d <distro> -e bash -c "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8090/m3u"
# → 200

# 但 Windows 侧连监听都不存在了
Get-NetTCPConnection -LocalPort 8090 -State Listen
# → 空
```

也就是 mirrored 的端口镜像**整体失效**。

### 根因

TUN 网卡被镜像进 WSL（`eth1 198.18.0.1/30`），并在 WSL 路由表里注入 24 条
`via 198.18.0.2` 条目：

```
0.0.0.0/2       via 198.18.0.2 dev eth1 metric 1
64.0.0.0/3      via 198.18.0.2 dev eth1 metric 1
128.0.0.0/2     via 198.18.0.2 dev eth1 metric 1
192.0.0.0/9     via 198.18.0.2 dev eth1 metric 1
...
```

这套路由破坏了 mirrored 的 `127.0.0.1 → loopback0` 映射，导致宿主机侧的
端口镜像挂掉。

### 试过的补救（都不彻底）

| 做法 | 效果 |
|---|---|
| 在 WSL 里删掉 `via 198.18.0.2 dev eth1` 的路由 | 通了一下，但核心会周期性重新注入 |
| 用 systemd timer 每 20 秒清理 | 窗口期内仍失败 |
| 用常驻服务每 2 秒清理 | 路由被清了，但**端口镜像本身已经坏了**，仍失败 |

**结论**：只要 WSL 是 mirrored 且 TUN 在跑，就修不好。必须换 nat。

## 路线 B：nat + portproxy（采用）

### 1. 切换 WSL 到 nat

```ini
# %USERPROFILE%\.wslconfig
[wsl2]
networkingMode=nat
```

```powershell
wsl --shutdown
Start-Sleep 10
# 取新地址
wsl -d <distro> -e bash -c "ip -4 -br addr show eth0"
# → eth0  UP  172.25.64.28/20
```

### 2. **必须重启 WSL 里的服务**（关键！）

刚切完 nat 时，Windows 能 ping 通 WSL，但**所有 TCP 端口都不通**。
原因是旧进程的 socket 还绑在切换前的命名空间里。

识别方法：

```powershell
# 宿主机：新起的临时监听可达，老服务不可达 → 说明 socket 陈旧
wsl -d <distro> -e bash -c "python3 -m http.server 19999 --bind 0.0.0.0 &"
Test-NetConnection <wsl-ip> -Port 19999    # → True
Test-NetConnection <wsl-ip> -Port 8090     # → False
```

修复：

```powershell
wsl -d <distro> -e bash -c "sudo systemctl restart iptv-api iptv-ysp iptv-cztv docker"
```

重启后：

```
port 8090 = OPEN
port 8095 = OPEN
port 8770 = OPEN
```

### 3. 配置 portproxy（监听端口要换！）

```powershell
$wslIp = '172.25.64.28'

# 注意：监听端口不能和 WSL 里已绑定的端口相同 → 用 1xxxx 段
$map = @(
  @{ listen = 18090; target = 8090 },   # IPTV 聚合器
  @{ listen = 18770; target = 8770 },   # 央视频
  @{ listen = 18095; target = 8095 },   # 浙江广电
  @{ listen = 2284;  target = 2283 }    # Immich
)
foreach ($m in $map) {
  netsh interface portproxy add v4tov4 `
    listenport=$($m.listen) listenaddress=0.0.0.0 `
    connectport=$($m.target) connectaddress=$wslIp
}
```

**为什么监听端口要错开**：如果 `portproxy` 想在 `0.0.0.0:8090` 监听，
而 WSL 服务已经占了 `8090`，就会绑定失败——规则存在但连接被拒。

### 4. 容器只绑 127.0.0.1 的情况

Immich 的 compose 原本是：

```yaml
ports:
  - '127.0.0.1:2283:2283'    # 只在 WSL 的 loopback 上发布
```

这样 portproxy 指向 `<wsl-ip>:2283` 必然失败（`curl 127.0.0.1:2283` 在 WSL 内却是 200）。

改成：

```yaml
ports:
  - '2283:2283'              # 0.0.0.0，NAT 下仅宿主机可达，安全
```

然后 `docker compose up -d <service>` 只重建这一个。

### 5. WSL 的 IP 会变 → 需要自动校正

nat 模式下每次重启 WSL 都会换 `172.x` 地址，静态 portproxy 就会失效。

方案：**每分钟对账的定时任务**（见 [`scripts/wsl-portproxy-update.ps1`](../scripts/wsl-portproxy-update.ps1)）。

```powershell
$act = New-ScheduledTaskAction -Execute 'powershell.exe' `
  -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File <script>'
$trg1 = New-ScheduledTaskTrigger -AtStartup
$trg2 = New-ScheduledTaskTrigger -Once -At (Get-Date) `
  -RepetitionInterval (New-TimeSpan -Minutes 1)
$pr = New-ScheduledTaskPrincipal -UserId '<user>' -LogonType Interactive -RunLevel Highest
Register-ScheduledTask -TaskName 'WSL-Portproxy-Update' `
  -Action $act -Trigger @($trg1,$trg2) -Principal $pr -Force
```

**必须用交互式用户，不能用 SYSTEM**：实测 SYSTEM 账户执行 `wsl.exe` 时
无法取得发行版上下文，脚本日志显示：

```
cannot resolve WSL IP (got: ), skip
```

换成 `-UserId '<user>' -LogonType Interactive` 后正常。

## 验证

```powershell
# 稳定性测试：连续 12 次、间隔 5 秒
1..12 | ForEach-Object {
  $a = curl.exe -s -o NUL -w '%{http_code}' -m 8 http://<host-ip>:18090/m3u
  $b = curl.exe -s -o NUL -w '%{http_code}' -m 8 http://<host-ip>:2284/
  "try $_ : IPTV=$a Immich=$b"
  Start-Sleep 5
}
```

**采用 nat 后的实测结果：12/12 全部 200，失败 0 次。**
（mirrored 下是 1–2 次成功后就永久失败。）

## 附带影响

改 nat 后，WSL **不再共享宿主机 IP**，意味着：

- WSL 内服务的 `public_url` 若写死了 `<host-ip>:原端口`，需要同步改成新映射端口
  （本例 IPTV 配置里 `public_url` 从 `:8090` 改成 `:18090`）；
- 已生成的播放列表文件里也可能内嵌旧端口，需要一并替换；
- WSL 出网走自己的 NAT，不再经过宿主机 TUN——对本场景（服务都是国内流量）反而是好事。

## 最终端口清单

| 服务 | 局域网地址 |
|---|---|
| IPTV 播放列表 | `http://<host-ip>:18090/m3u` |
| 央视频 | `http://<host-ip>:18770/` |
| 浙江广电 | `http://<host-ip>:18095/` |
| Immich | `http://<host-ip>:2284/` |
| HomeAssistant（**保留原端口**） | `http://<host-ip>:8123/` ← 推荐 |
| HomeAssistant（备用） | `http://<host-ip>:18123/` |
| AdGuard 面板 | `http://<host-ip>:3000/`（原生 Windows，无需转发） |

## 补充：容易被漏掉的服务 —— HA 用 host 网络模式

HomeAssistant 容器常常以 `network_mode: host` 运行（`docker ps` 的 PORTS 列是空的）。
此时它**直接**在 WSL 上监听 8123，而不是通过 docker-proxy 发布端口。

两个后果：

1. 它不会自动出现在 portproxy 里 —— **必须手动加规则**，否则局域网打不开 HA；
2. 它还会额外开一些动态端口。实测同一 PID 上了 `8123` 和 `21063`；
   若装了摄像头相关集成（go2rtc），还会出现 `18554`(loopback) 与 `18555`(all)。

识别方法：

```powershell
# 宿主机能连，局域网连不上 → 就是缺 portproxy
Test-NetConnection <wsl-ip> -Port 8123      # True
curl.exe -s -o NUL -w '%{http_code}' http://<host-ip>:8123/   # 000
```

再看是谁在监听，确认是 host 网络还是 docker 发布：

```wsl
docker inspect <container> --format '{{.HostConfig.NetworkMode}}'
ss -lntp | grep -E ':(8123|18555)'
```

处理：

```powershell
netsh interface portproxy add v4tov4 listenport=18123 listenaddress=0.0.0.0 `
  connectport=8123 connectaddress=<wsl-ip>
```

**不要**默认认为"容器在跑 = 局域网能访问"。本次就是这样漏掉 HA 的：
`docker ps` 显示 `Up 2 hours`，但 PORTS 列为空，portproxy 里也没有 8123。

### 性能数据（参考）

HA 以 host 网络运行时的实测占用：

| 指标 | 值 |
|---|---|
| CPU | 0.13% |
| 内存 | 473 MiB / 5.79 GiB |

同时它的日志在正常滚动（传感器状态 POST 返回 200），可用来确认"容器活着且在干活"，
比只看 `Up` 状态可靠。

## 教训：改端口别忘了"兼容旧地址"

把服务搬到新端口（例如 `8090 → 18090`）时，**服务端是通了，客户端会挂**。

真实现象：手机一直连 `:8123`（HomeAssistant），而新版只暴露了 `:18123`。
代理日志里刷：

```
dial DIRECT ... <phone> --> <host-ip>:8123 error: dial tcp ... failed
```

用户只会说"手机不行"，但服务端所有检查都正常——因为问题在**客户端存的旧 URL**。

### 处理原则

1. **能用原端口就用原端口**。nat 模式下原端口在宿主机通常是空闲的
   （服务绑在 WSL 命名空间里），可以同时绑原端口转发；
2. 只有在原端口确实被占用时，才改用偏移端口（见 `PIT-011`）；
3. **两个映射都写进对账脚本**，否则 WSL 重启后兼容端口会丢。

```powershell
# 保留原端口 + 备用端口
netsh interface portproxy add v4tov4 listenport=8123  listenaddress=0.0.0.0 connectport=8123 connectaddress=<wsl-ip>
netsh interface portproxy add v4tov4 listenport=18123 listenaddress=0.0.0.0 connectport=8123 connectaddress=<wsl-ip>
```

### 排查这类问题的最快路径

不要先查服务端，**先看代理日志里的失败目标端口**：

```powershell
Select-String -Path <mihomo log> -Pattern '192\.168\.31\.' |
  Where-Object { $_.Line -match 'error' } |
  ForEach-Object { if ($_.Line -match '-->\s*([^\s:]+):(\d+)') { $Matches[1] + ':' + $Matches[2] } } |
  Group-Object | Sort-Object Count -Descending
```

如果某个 `<host-ip>:<port>` 反复失败，而该端口在宿主机没有监听，
基本就是这个问题。