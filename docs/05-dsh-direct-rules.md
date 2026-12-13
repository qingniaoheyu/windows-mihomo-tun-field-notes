# 05 · 代理一开，AI 客户端就掉线（规则顺序的坑）

> 对应 `PIT-007`。**这是本次调试中最隐蔽、也最"冤"的一个坑：自己写的规则害了自己。**

## 现象

启用代理后，桌面 AI 客户端（DSH）开始出现：

- "模型找不到"
- 频繁掉线、自动重试
- 但**同一台机器上浏览器翻墙完全正常**

关掉代理，客户端立刻恢复。看起来像"代理影响了客户端"。

## 真正的日志证据

mihomo 日志里出现两组截然不同的行：

```
# ❌ 被送去代理（慢、超时）
[TCP] ... --> api.deepseek.com:443
        match DomainKeyword(deepseek) using <proxy-group>

# ✅ 正确直连
[TCP] ... (MyApp.exe) --> www.workbuddy.cn:443
        match ProcessName(MyApp.exe) using DIRECT
```

同一个客户端，**有的域名直连、有的走代理**。走代理的那几个恰好是 API 域名。

## 根因：规则顺序

配置里是这样写的（错误版本）：

```yaml
rules:
  - DOMAIN-SUFFIX,google.com,PROXY
  # ... 一堆关键词规则 ...
  - DOMAIN-KEYWORD,deepseek,PROXY     # ← 第 20 条（凶手）
  - PROCESS-NAME,MyApp.exe,DIRECT     # ← 第 21 条（保护规则，来晚了）
```

**规则是自上而下、首个匹配即生效。** 所以：

1. 客户端请求 `api.deepseek.com`；
2. 第 20 条 `DOMAIN-KEYWORD,deepseek` 先命中 → 送去代理；
3. 第 21 条的进程保护规则**根本没机会执行**。

### 为什么这条规则是错的

`api.deepseek.com` 解析到的是**国内 CDN**（实测 `112.49.40.58` / `183.253.56.58`，
中国移动 IP，Tencent EdgeOne），本来就是国内服务，**根本不需要代理**。

绕道国外机场后：

| 路径 | HTTP | 耗时 |
|---|---|---|
| 直连 | 401（正常鉴权响应） | **0.09 s** |
| 经代理 | 401 | **1.29 s**（慢 14 倍） |

LLM API 是长连接 + 低延迟敏感，14 倍延迟 + 节点抖动 = 超时 = "模型找不到"。

## 三步定位法

```powershell
# ① 直连 vs 代理 的延迟差
curl.exe -s -o NUL -w 'direct:  %{http_code} %{time_total}s\n' -m 10 https://<api-host>/
curl.exe -s -o NUL -w 'proxied: %{http_code} %{time_total}s\n' -m 20 -x http://127.0.0.1:<port> https://<api-host>/

# ② 看核心日志里这个域名的走向
Select-String -Path <log> -Pattern '<api-host>' |
  Select-Object -Last 5 | ForEach-Object { $_.Line }

# ③ 打印规则前 N 条，检查是否有 DOMAIN-* 排在 PROCESS-NAME 之前
$cfg = Get-Content <config> -Raw
$lines = $cfg -split "`n"
$idx = ($lines | Select-String '^rules:').LineNumber
$lines[$idx..($idx+40)]
```

**判据**：如果日志里 `match DomainKeyword(...)` 出现在你期望直连的域名上，
而对应进程的 `match ProcessName(...)` 从未出现——就是顺序问题。

## 修复

### 正确顺序

```yaml
rules:
  # ===== 第一优先：进程级直连（任何域名规则都不能抢） =====
  - PROCESS-NAME,MyApp.exe,DIRECT
  - PROCESS-NAME,MyApp,DIRECT

  # ===== 第二优先：该应用依赖的域名，显式直连 =====
  - DOMAIN-SUFFIX,<vendor>.com,DIRECT
  - DOMAIN-SUFFIX,<vendor>svc.com,DIRECT
  - DOMAIN-SUFFIX,<telemetry>.com,DIRECT
  - DOMAIN-SUFFIX,<relay>.cn,DIRECT

  # ===== 之后才是代理规则 =====
  - DOMAIN-SUFFIX,google.com,PROXY
  - DOMAIN-KEYWORD,youtube,PROXY
  # ...
```

### 同时要做

1. **删掉** `DOMAIN-KEYWORD,<vendor>,PROXY` 这类"看名字像 AI 就送出国"的规则；
2. 把进程规则去重（保留一条即可）；
3. 改完重启服务，**用日志验证**（不要只看客户端是否恢复）。

## 验证（实测通过）

```
api.deepseek.com  -> DIRECT
dsh.r2049.cn      -> DIRECT
www.workbuddy.cn  -> DIRECT
```

延迟回到 **0.09 s**，客户端不再掉线。

## 为什么这类错误特别容易犯

反思一下，错在思维惯性：

> "DeepSeek 是 AI，AI 需要翻墙" → 加一条关键词代理规则

但事实是：**国产 AI 服务的 API 在国内，翻墙反而是负优化**。
同理适用于：`*.aliyun.com`、`*.tencentcloud.com`、`*.baidu.com`、
以及任何在境内有 CDN 的服务。

### 通用原则

> **判断是否该走代理，看"服务端点在哪里"，不是看"这个品牌听起来像不像国外"。**
>
> 一个可靠的自检：`Resolve-DnsName <domain>` 出来的 IP 属于国内运营商段 → 直连。

## 顺带一提：`find-process-mode`

如果用了 `find-process-mode: strict`，进程匹配更精确，但**必须在规则里给足进程名**。
而 `PROCESS-NAME` 对 TUN 进来的流量有时无法归属到具体进程，所以在
**"本机应用"场景**下不要只依赖进程规则，**同时**写上域名级 DIRECT 规则做双保险。

这一点是本坑的深层教训：**进程规则 + 域名规则，双写才稳。**