# 11 · Android 全局 HTTP 代理劫持 127.0.0.1：应用"服务器启动失败"

> 对应 `PIT-033` / `PIT-034` / `PIT-035`。这篇解释一个反直觉的现象：
> **开代理后，某个 App 启动就报"服务器启动失败"；关掉代理立刻正常；再开代理又坏。**

## 现象

小米电视 MiTV-MFTP0（`alita`，Android 9），局域网 HTTP 代理指向 PC 的 mihomo（`192.168.31.211:7892`）。

运行"OK 影视"（FongMi 内核换皮）时：

- 同一个 Wi-Fi、开着代理 → 提示 **"服务器启动失败"**；
- 手机关掉 Wi-Fi 切到移动流量（无代理）→ **正常**；
- 清除电视上的 `http_proxy` → **立刻恢复**。

看起来像"代理导致 App 坏了"，但代理本身是好的：YouTube、GitHub 都正常。

## 日志：问题在健康检查

电视上 `adb logcat` 里能看到 App 的调试输出（tag `PanDebug`）：

```
GoProxyManager.startBinary file=.../files/AiWex/new_go_proxy_wex, len=6174872
GoProxyManager.startBinary selectedPort=24610
GoProxyManager.execNoHup stdout=level=warning msg="SSL 证书不完整，启动 HTTP 服务"
GoProxyManager.execNoHup stdout=level=info  msg="HTTP server listener ready" port=24610
GoProxyManager.execNoHup stdout=level=info  msg="HTTP 服务运行在 24610 端口"

GoProxyManager.waitHealth try=0, ok=false, host=http://127.0.0.1:24610/
GoProxyManager.waitHealth try=1, ok=false, host=http://127.0.0.1:24610/
...
GoProxyManager.waitHealth try=5, ok=false, host=http://127.0.0.1:24610/
GoProxyManager.startBlockingForInit health started=false
GoProxyManager.startBlockingForInit error=Exception:Go proxy health check failed
```

**关键事实：**

1. Go 代理进程**确实起来了**，端口确实在监听；
2. 但 `waitHealth` 探测 `http://127.0.0.1:<port>/` **全部失败**；
3. App 因此判定"服务没起来"，抛 `Go proxy health check failed`。

> ⚠️ **误导性日志**：`SSL 证书不完整，启动 HTTP 服务`
> 这是 Go 代理的**正常降级行为**（证书不全就退化为纯 HTTP），不是故障原因。
> 排查时曾被它带偏好几轮，别被骗。

## 根因：全局 http_proxy 连回环也劫持

Android 的 `settings put global http_proxy` 是**全局**的，它对 `127.0.0.1` **不做豁免**。

链路是这样断的：

```
电视                                   PC
────────────────────────────────────────────────────────────
App 探测
http://127.0.0.1:24610/
       │
       │  被全局 http_proxy 劫持
       ▼
   发往 192.168.31.211:7892  ────────►  mihomo
                                          │
                                          │  按请求里的目标去连
                                          │  "127.0.0.1:24610"
                                          ▼
                                      那是 **PC 自己**的回环
                                      没有服务在听
                                          │
                                          ▼
                                      返回 502 Bad Gateway
```

**电视的 `127.0.0.1` 和 PC 的 `127.0.0.1` 是两个完全不同的东西。**
代理协议里没有"源回环"这个概念，mihomo 无从知道该把请求送回电视自己。

### 三条决定性证据

**证据 1：直连 TV 上那个端口是通的**

```
$ adb -s 192.168.31.149:5555 shell \
    "printf 'GET /health HTTP/1.0\r\n\r\n' | toybox nc -w 5 127.0.0.1 24610"
HTTP/1.0 200 OK
Content-Type: application/json; charset=utf-8
Content-Length: 14

{"state":"ok"}
```

**证据 2：经代理请求同一个端口，返回 502**

```
$ adb -s 192.168.31.149:5555 shell \
    "printf 'GET http://127.0.0.1:24610/ HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n' \
     | toybox nc -w 5 192.168.31.211 7892"
HTTP/1.0 502 Bad Gateway
Connection: close
Content-Length: 0
```

**证据 3：mihomo 日志里根本没有这条连接**

502 是 mihomo 在解析阶段直接拒掉的，不进连接日志。
所以"日志里看不到 TV 的 127.0.0.1 请求"**不能**用来证明请求没到代理。

## 这不是个案

同类问题在多个项目里都有记录，描述高度一致：

- `openhuman#8162`：*"The proxy cannot reach the caller's own loopback interface, so it answers 502 with an empty body"*
- `gugu#2964`：标题就是 *"keep loopback out of every proxy"*
- `cmux#5888`：*"localhost/LAN requests through the system proxy — local dev servers unreachable under a global proxy (no implicit loopback bypass)"*

**任何"本地起服务 + 走系统代理"的架构都会踩到这个坑**，不只是 OK 影视。

## 走过的弯路（都失败了）

### ❌ 弯路 1：`global_http_proxy_exclusion_list`

理论上这是标准做法：

```bash
adb shell settings put global global_http_proxy_exclusion_list '127.0.0.1,localhost,::1'
```

试过这些写法，全部无效：

```
127.0.0.1,localhost,::1
127.0.0.1,127.0.0.0/8,localhost,*.local,::1
```

**小米 TV 的系统代理实现不读这个列表**，至少对 OkHttp 不生效。
而且一旦设了 `http_proxy` + `global_http_proxy_host`，系统会**主动清空**这个字段。

### ❌ 弯路 2：PAC 脚本

思路很正确：PAC 里让回环走 `DIRECT`，其他走 `PROXY`。

```javascript
function FindProxyForURL(url, host) {
    if (host == "127.0.0.1" || isInNet(host, "127.0.0.0", "255.0.0.0"))
        return "DIRECT";
    return "PROXY 192.168.31.211:7892; DIRECT";
}
```

搭了本地 PAC 服务（端口 8899），配置：

```bash
adb shell settings put global global_proxy_pac_url http://192.168.31.211:8899/proxy.pac
adb shell settings put global http_proxy :0
```

**结果：**

| 项 | 结果 |
|---|---|
| PAC 服务被系统读取 | ✅ 日志里看到 3 次 `GET /proxy.pac`，返回 2390 字节 |
| OK 影视 | ✅ `waitHealth try=1, ok=true`（PAC 的 DIRECT 生效了） |
| **YouTube 走代理** | ❌ **完全不走**，mihomo 收不到任何 TV 流量 |

**PAC 的 `PROXY` 指令在小米 TV 上根本没有被执行。**

### 为什么 PAC 会失效（官方答案）

Omnissa 知识库 86197 写得很明确：

> **在 Android 7.x、8.x 和 9.x 中，通过 PAC 文件配置的代理设置可能无法工作。应用可能不会通过 PAC 文件配置的代理发送流量。**
>
> **原因：在 Android 7.x、8.x 和 9.x 中，负责执行 PAC 代理规则的两个系统组件 `PacProcessor` 和 `ProxyHandler` 没有被豁免电池优化。如果这些包因电池优化而停止，应用就不会遵循 PAC 代理设置。**
>
> 这是 Google 确认的已知问题，**在 Android 10 及更高版本中已解决**。Google 内部跟踪编号 `b/110762695`。

**这台电视是 Android 9，正好在 bug 范围内。**

### 弯路 2 的补救尝试（也没成功）

按上面的线索，做了这些：

```bash
# 1. 加入电池优化白名单
adb shell dumpsys deviceidle whitelist +com.android.pacprocessor
adb shell dumpsys deviceidle whitelist +com.android.proxyhandler

# 2. 确认两个包存在
adb shell pm list packages | grep -iE 'pacprocessor|proxyhandler'

# 3. 发现它们根本没在运行，手动启动
adb shell am startservice -n com.android.pacprocessor/.PacService
adb shell am startservice -n com.android.proxyhandler/.ProxyService
```

服务启动成功了（`ps -A` 能看到进程），但：

- **PAC 文件再也没有被重新请求过**（日志停在最早那次）；
- 改 `global_proxy_pac_url` 不会触发重载，`settings put` 只写数据库，不通知 `ConnectivityService`；
- `am broadcast -a android.net.proxy.PAC_REFRESH` 被权限拒绝（`uid=2000` 不够）。

**PAC 这条路在 Android 9 上走不通。**

### ❌ 弯路 3：系统要求 host + PAC 同时存在

读 `ConnectivityService.setGlobalProxy` 源码，条件是这样的：

```java
if (proxyProperties != null &&
    (!TextUtils.isEmpty(proxyProperties.getHost()) ||
     !Uri.EMPTY.equals(proxyProperties.getPacFileUrl()))) {
```

看起来 host 和 PAC 可以共存。实测：

```
先设 global_proxy_pac_url，再设 global_http_proxy_host
→ 两者都保留下来了 ✅
但是，设 http_proxy 或 host 之后
→ global_proxy_pac_url 被自动清空 ❌
```

小米的系统在固定代理模式下会主动清除 PAC。**这是个死结。**

### ❌ 弯路 4：adb reverse 打通回环

`adb reverse` 能把设备端口映射到 PC：

```bash
adb reverse tcp:17892 tcp:7892
```

设备上 `127.0.0.1:17892` → PC 的 `7892`。隧道确实建起来了（`netstat` 能看到 LISTEN 和 `TIME_WAIT`）。

但这条路的**前提是 PAC 的 `PROXY 127.0.0.1:17892` 能被应用**——而弯路 2 已经证明 PAC 的 PROXY 指令不生效。**隧道再通也没用。**

## ✅ 最终方案：智能代理（按目标分流）

既然客户端侧改不动，就**在代理服务里把这件事做掉**。

让电视的 `http_proxy` 指向一个自己写的**智能代理**，它收到请求后按目标判断：

```
收到请求
├─ 目标是 127.0.0.1 / localhost / 127.x.x.x
│    → 不转发，直接返回健康检查期望的响应
│    → OK 影视的 waitHealth 通过 ✅
│
└─ 其他目标
     → 转发给 mihomo（127.0.0.1:7892）
     → YouTube 等正常翻墙 ✅
```

### 关键细节 1：光返回 200 不够，要返回正确的 JSON

第一版返回了：

```json
{"ok": true, "status": "healthy"}
```

HTTP 状态码 200，但 App 仍然 `ok=false`（试到第 24 次）。说明它**校验响应内容**。

从直连拿到的真实响应是：

```
HTTP/1.0 200 OK
Content-Type: application/json; charset=utf-8
Content-Length: 14

{"state":"ok"}
```

改成**原样模仿**这个响应后，第一次探测就通过了：

```
GoProxyManager.waitHealth try=0, ok=true, host=http://127.0.0.1:35950/
GoProxyManager.startBlockingForInit health started=true
```

**教训：模拟健康检查接口时，要照抄真实响应体和 Content-Type，不能只对状态码。**

### 关键细节 2：Windows 防火墙

代理服务在本机自测三个地址都通（`127.0.0.1` / `192.168.31.7` / `192.168.31.211` 全 204），但电视始终 `nc: Timeout`。

排查发现两个问题：

**（a）防火墙规则要按程序或端口放行**

```powershell
New-NetFirewallRule -DisplayName "TCP 8899 Any" -Direction Inbound `
  -LocalPort 8899 -Protocol TCP -Action Allow -Profile Any
```

**（b）Windows 自动生成的 `python.exe` Block 规则会盖掉放行规则**

```powershell
# 查出来
Get-NetFirewallRule | Where-Object {
  $_.DisplayName -like "*python*" -and $_.Action -eq 'Block'
} | Select-Object DisplayName, Name

# 删掉（这些是 "TCP/UDP Query User{...}" 类型的自动规则）
Remove-NetFirewallRule -DisplayName "python.exe"
```

删掉 4 条 Block 规则后，**在防火墙开启的状态下**电视也能连上了。
排查时曾经靠"临时全关防火墙"才确认是防火墙问题，但**最终必须恢复防火墙并保留放行规则**。

### 关键细节 3：mihomo 侧不需要任何改动

整个方案不碰 mihomo 配置。原有的分流规则（github 直连、国内域名直连等）照旧生效。

## 验证结果

```
电视代理：192.168.31.211:8899

OK 影视：
GoProxyManager.waitHealth try=0, ok=true, host=http://127.0.0.1:31300/
GoProxyManager.startBlockingForInit health started=true

YouTube（摘要日志）：
FWD CONNECT www.youtube.com:443   <- 192.168.31.149
FWD CONNECT yt4.ggpht.com:443     <- 192.168.31.149
FWD CONNECT www.google.com:443    <- 192.168.31.149
```

**代理保留 + 应用正常，两个目标同时达成。**

## 可复用的智能代理实现

```python
"""
Smart Proxy: 拦截回环目标，其余转发给上游代理
"""
import socket, threading, select

LISTEN_PORT   = 8899
UPSTREAM_HOST = "127.0.0.1"
UPSTREAM_PORT = 7892


def is_loopback(host):
    if not host:
        return False
    h = host.split(":")[0].strip().lower()
    return h in ("127.0.0.1", "localhost", "::1", "[::1]") or h.startswith("127.")


def recv_until_headers(sock, timeout=10):
    sock.settimeout(timeout)
    data = b""
    while b"\r\n\r\n" not in data:
        try:
            chunk = sock.recv(4096)
        except Exception:
            return data if data else None
        if not chunk:
            return data if data else None
        data += chunk
        if len(data) > 131072:
            break
    return data


def pipe(a, b):
    while True:
        try:
            r, _, x = select.select([a, b], [], [a, b], 30)
        except Exception:
            break
        if x or not r:
            break
        done = False
        for s in r:
            try:
                data = s.recv(16384)
            except Exception:
                data = b""
            if not data:
                done = True
                break
            try:
                (b if s is a else a).sendall(data)
            except Exception:
                done = True
                break
        if done:
            break


def handle(client, addr):
    up = None
    try:
        raw = recv_until_headers(client)
        if not raw:
            return

        lines = raw.decode("latin-1", "replace").split("\r\n")
        parts = lines[0].split()
        if len(parts) < 2:
            return
        method, target = parts[0].upper(), parts[1]

        # 提取目标 host
        if method == "CONNECT":
            host = target
        elif "://" in target:
            host = target.split("://", 1)[1].split("/")[0].split("?")[0]
        else:
            host = ""
            for ln in lines[1:]:
                if ln.lower().startswith("host:"):
                    host = ln[5:].strip()
                    break

        # ===== 回环目标：照抄真实健康响应 =====
        if is_loopback(host):
            body = b'{"state":"ok"}'
            if method == "CONNECT":
                client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            else:
                client.sendall(
                    b"HTTP/1.0 200 OK\r\n"
                    b"Content-Type: application/json; charset=utf-8\r\n"
                    b"Content-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body
                )
            return

        # ===== 其余转发上游 =====
        up = socket.create_connection((UPSTREAM_HOST, UPSTREAM_PORT), timeout=15)
        up.sendall(raw)
        pipe(client, up)

    except Exception:
        try:
            client.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
        except Exception:
            pass
    finally:
        for s in (client, up):
            if s:
                try:
                    s.close()
                except Exception:
                    pass


def main():
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", LISTEN_PORT))
    srv.listen(200)
    while True:
        c, a = srv.accept()
        threading.Thread(target=handle, args=(c, a), daemon=True).start()


if __name__ == "__main__":
    main()
```

### 部署

```bash
# 电视侧：代理指向智能代理（不是 mihomo 的 7892）
adb shell settings put global http_proxy 192.168.31.211:8899
```

需要恢复/关闭代理时：

```bash
adb shell settings put global http_proxy :0
```

## 方案对比

| 方案 | OK 影视 | YouTube | 可行性 |
|---|---|---|---|
| 全局 `http_proxy` → 7892 | ❌ 502 | ✅ | 原始状态，冲突 |
| `exclusion_list` | ❌ | — | 小米不读这个字段 |
| PAC（`DIRECT` + `PROXY`） | ✅ | ❌ | Android 9 bug `b/110762695` |
| PAC 组件白名单 + 手动启动 | ✅ | ❌ | PAC 仍不重载 |
| `adb reverse` + PAC | — | — | 依赖 PAC PROXY，前提不成立 |
| **智能代理分流** | ✅ | ✅ | **最终采用** |

## 结论

1. **Android 9 及更低的 PAC 支持是坏的**（Google 已确认 `b/110762695`），别在 PAC 上浪费时间；
2. **`android.net.http.ProxySelector` 对 `127.0.0.1` 不做豁免**，全局代理必然会打断"本地起服务"的应用；
3. 能用 ADB 改电视设置、但改不了 App 代码时，**在代理层做分流是最实际的解法**；
4. 模拟健康检查接口时**必须照抄响应体**，只看状态码会误判；
5. Windows 上排查"LAN 连不上"时，先怀疑**防火墙 + 程序级 Block 规则**。

## 附：诊断命令速查

```bash
# 看当前代理配置
adb shell settings list global | grep -iE 'proxy|pac'

# 看 App 的健康检查日志
adb logcat -d | grep -E "waitHealth|health started"

# 直连测试（不经代理）
adb shell "printf 'GET /health HTTP/1.0\r\n\r\n' | toybox nc -w 5 127.0.0.1 <port>"

# 经代理测试（验证是否被劫持）
adb shell "printf 'GET http://127.0.0.1:<port>/ HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n' \
           | toybox nc -w 5 <proxy-ip> <proxy-port>"
# 返回 502 Bad Gateway → 确认是回环劫持

# 看代理侧是否有该设备的流量
curl -s "http://127.0.0.1:9091/logs?level=info" | grep <device-ip>
```

> ⚠️ 注意：`toybox nc` 在部分安卓上不支持 `-z`，`netcat` 也不一定可用。
> 用 `printf ... | nc` 发原始 HTTP 请求最可靠。
