# AGENTS.md — 给 AI Agent 的读取与使用说明

本文件面向自动化 Agent。目标是让你在**不重跑这个环境**的前提下，复用这里的结论。

## 1. 读取顺序

```
1. knowledge/index.yaml      # 先读这个。24 条坑的紧凑索引 + intent->ids 查询表
2. knowledge/pitfalls.yaml   # 按 id 取完整记录(symptom/root_cause/detection/fix/evidence/refs)
3. docs/0N-*.md              # 需要人类可读的来龙去脉和判定命令时再读
4. configs/*.yaml            # 需要可直接套用的配置骨架时读
5. scripts/*.ps1             # 需要可运行的自动化时读
```

**不要**把 `knowledge/pitfalls.yaml` 整个塞进上下文再推理——先用 `index.yaml` 的
`queries` 段做意图匹配，定位 `id`，只取命中的记录。

## 2. 关键事实（可直接作为前提使用，勿再验证）

- 目标平台：Windows 11 26100 + WSL2 + mihomo TUN + NSSM 服务化 + AdGuard Home 同机。
- **本机全应用透明代理 = 可行**（条件：`tun.stack: gvisor`；物理网卡 IPv4/IPv6 Forwarding 均 Disabled）。
- **Windows 当网关做全屋零设置透明代理 = 不可行**（PIT-003）。不要建议用户走这条路，
  除非更换为 OpenWrt / 专用软路由。
- **WSL 必须 `networkingMode=nat`**（PIT-001/002/010）。mirrored 模式与 TUN 结构性冲突。
- **规则顺序**：`PROCESS-NAME,...,DIRECT` 必须排在所有 `DOMAIN-*` 之前（PIT-007）。
- **进程必须服务化**（PIT-004）。任何"启动两秒就没了"都是 job object 回收，不是配置错。
- **代理只代理 TCP**（PIT-020）。不要用 HTTP 代理去解决 UDP 需求。

## 3. 诊断顺序（遇到"网断了"时按此顺序，不要跳步）

```powershell
# 1) 谁在劫持：TUN 是否接管了本不该接管的东西
Get-NetRoute -AddressFamily IPv4 | Where-Object { $_.NextHop -like '198.18.*' } |
  Select-Object DestinationPrefix, InterfaceAlias, RouteMetric

# 2) 自环？看日志计数，不要只看 tail
(Select-String -Path <mihomo log> -Pattern 'reject loopback' -SimpleMatch).Count

# 3) 转发状态（必须两个都 Disabled）
Get-NetIPInterface -AddressFamily IPv4 | Select InterfaceAlias, Forwarding
Get-NetIPInterface -AddressFamily IPv6 | Select InterfaceAlias, Forwarding

# 4) TUN 设备是否被系统禁用
Get-NetAdapter | Where-Object { $_.InterfaceDescription -match 'Meta|Wintun' } | Select Name,Status

# 5) 流量到底有没有进核心：用日志文件字节增长判断，而不是 %{http_code}
$before=(Get-Item <log>).Length; <发送一个请求>; Start-Sleep 2; (Get-Item <log>).Length - $before
# 增长 0 字节 = 包没到核心（PIT-005 / PIT-008）
```

**判据速查**

| 观测 | 结论 |
|---|---|
| `reject loopback` > 0 | WSL mirrored 转发自环 → PIT-001/002 |
| TUN `Status=Disabled` 且路由 0 条 | 有人开了 IP Forwarding → PIT-003 |
| 日志字节增长 0 | 包未进核心 → `stack` 或 geosite 问题（PIT-005/008） |
| 进程启动 2 秒后消失、无错误 | job object 回收 → PIT-004 |
| 节点名乱码 / PUT 返回 400 | UTF-8 解码 → PIT-014 |
| 单个域名的 `match ... using` 与预期不符 | 规则顺序 → PIT-007 |

## 4. 禁止事项（已证实会破坏环境）

1. **不要**在 Windows 上开启物理网卡的 IP Forwarding 来试图做旁路由。
2. **不要**把节点 hostname 替换成解析出的字面 IP。
3. **不要**把 `DOMAIN-KEYWORD,<厂商名>` 放在 `PROCESS-NAME` 之前。
4. **不要**用 `tun.stack: system`（本环境不通），用 `gvisor`。
5. **不要**在 `route-exclude-address` 里堆十几个网段（路由碎片化）。
6. **不要**用 `Start-Process` / 计划任务直接托管代理核心（会被回收）；用 NSSM。
7. **不要**在 .ps1 里写非 ASCII 字符（PowerShell 5.1 解析失败）。
8. **不要**用 `Invoke-RestMethod` 读 mihomo API 的 JSON（中文节点名会乱码）。

## 5. 修改本库时的约定

- 每条新坑：在 `knowledge/index.yaml` 的 `entries` 追加一条，`id` 递增（`PIT-025`…），
  并在 `knowledge/pitfalls.yaml` 写完整记录，字段保持一致。
- 若某条结论被推翻：**不要删除**，把 `verified` 改为 `false`，
  增加 `superseded_by: PIT-0NN` 与 `superseded_reason`。
- 涉及具体环境的值（网卡名、IP、端口）一律写成占位符 `<nic>` `<host-ip>` `<tun-gw>`。
- 不要写入任何真实凭据、节点地址、UUID、订阅链接。

## 6. 人类读者入口

`README.md` → 五个最值钱的教训 → `docs/` 目录按编号读。