# 08 · 编码陷阱：PowerShell 5.1 / 中文 / UTF-8

> 对应 `PIT-014` / `PIT-015`。这两个坑不影响系统，但会让**所有自动化脚本失效**，
> 且报错信息极具误导性。

## 坑一：PS 5.1 读 JSON 会把中文节点名解码成乱码

### 现象

通过 mihomo API 读取节点列表，节点名变成：

```
ð¦ðº AUæ¾³å¤§å©äº1
```

（正常应是 `🇦🇺 AU澳大利亚1`）

接着任何"用这个名字去切换节点"的调用都失败：

```powershell
Invoke-RestMethod -Uri "http://127.0.0.1:9091/proxies/<group>" -Method Put ...
# → 远程服务器返回错误: (400) 错误的请求。
```

### 根因

`Invoke-RestMethod` / `Invoke-WebRequest` 在 Windows PowerShell 5.1 里
用当前代码页解码响应体，而不是 UTF-8。UTF-8 字节被当成 Latin-1 读进来，中文和 emoji 全毁。

### 解法：把字节搬运交给 curl

```powershell
# ❌ 会乱码
$all = Invoke-RestMethod -Uri "$api/proxies"

# ✅ 正确：curl 拿到原始字节，管道按 UTF-8 解码
$raw = & curl.exe -s -m 10 "$api/proxies" | Out-String
$all = $raw | ConvertFrom-Json
$all.proxies.PSObject.Properties | Where-Object { $_.Value.type -eq 'Vless' } |
  ForEach-Object { $_.Name }     # 中文/emoji 正常
```

### 发送请求体也必须保留字节

用 `-Body (UTF8 bytes)` 仍可能出问题，最稳的是**写到文件再 `--data-binary`**：

```powershell
$bodyFile = '<temp>\body.json'
[IO.File]::WriteAllText(
  $bodyFile,
  (@{ name = $nodeName } | ConvertTo-Json -Compress),
  (New-Object System.Text.UTF8Encoding($false))   # 无 BOM
)
& curl.exe -s -m 8 -X PUT `
  -H 'Content-Type: application/json' `
  --data-binary "@$bodyFile" `
  "http://127.0.0.1:9091/proxies/$escapedGroup"
```

要点：
- `EscapeDataString` 只需要对 **group 名**做 URL 编码；
- 节点名放在 body 里，**不要**放进 URL；
- 文件用 **无 BOM 的 UTF-8**。

## 坑二：.ps1 里有中文 → 解析报错

### 现象

一段看起来完全正确的 PowerShell 脚本，报：

```
表达式或语句中包含意外的标记"..."
字符串缺少终止符
子表达式中缺少右括号
```

错误行号指向看似无辜的行。

### 根因

无 BOM 的 UTF-8 脚本被 5.1 按 ANSI 读取，多字节字符把 token 流搞乱。
典型触发点：**中文出现在字符串里 + 紧邻变量插值**，例如：

```powershell
"  第$_次: $c"      # 中文 + $变量，极易炸
```

### 解法 A（推荐）：脚本纯 ASCII

自动化脚本一律 ASCII，中文用码点拼接：

```powershell
# "以太网 2"
$nic = ([char]0x4EE5 + [char]0x592A + [char]0x7F51 + ' 2')

# "超实惠加速"（用作 URL 编码前的中文）
$group = ([char]0x8D85 + [char]0x5B9E + [char]0x60E0 + [char]0x52A0 + [char]0x901F)
```

常用码点速查：

| 字 | 码点 |
|---|---|
| 以 | 0x4EE5 |
| 太 | 0x592A |
| 网 | 0x7F51 |
| 超 | 0x8D85 |
| 实 | 0x5B9E |
| 惠 | 0x60E0 |
| 加 | 0x52A0 |
| 速 | 0x901F |
| 自 | 0x81EA |
| 动 | 0x52A8 |
| 选 | 0x9009 |
| 择 | 0x62E9 |

### 解法 B：改脚本编码

存成 **UTF-8 with BOM**，或改成 UTF-16LE。但这样每次编辑都可能被工具改回无 BOM，
所以**方案 A 更可靠**。

### 解法 C：避免"中文紧邻变量插值"

```powershell
# ❌ 危险
"  第$i次: $c"
# ✅ 安全（用 ${} 明确边界，但仍有编码风险）
"  try ${i}: $c"
```

`$i:` 会被解析成"驱动器限定变量"，这是另一个独立陷阱。

## 校验脚本是否 ASCII

```powershell
$p = '<script>.ps1'
$bytes = [IO.File]::ReadAllBytes($p)
"non-ASCII bytes = " + (($bytes | Where-Object { $_ -gt 127 }).Count)

# 语法检查（不执行）
$errs = $null
[System.Management.Automation.PSParser]::Tokenize(
  ([IO.File]::ReadAllText($p)), [ref]$errs) | Out-Null
if ($errs.Count -eq 0) { 'syntax OK' } else { $errs | Select-Object -First 3 | ForEach-Object { $_.Message } }
```

## 其他相关小坑

### 中文文件名读取

用 `Get-ChildItem` 枚举后用 `.FullName`，不要手拼路径字符串。

```powershell
$f = Get-ChildItem -LiteralPath $dir -File -Force |
     Where-Object { $_.Name -like 'wifi*' -and $_.Name -like '*.txt' } |
     Select-Object -First 1
$text = [IO.File]::ReadAllText($f.FullName)
```

### `Set-Clipboard -Value ''`

传空字符串会报"值不能为 null"。需要清空时用
`Set-Clipboard -Value ' '` 或干脆跳过。

### `SendKeys` 的关键字

`[System.Windows.Forms.SendKeys]::SendWait('{SHIFT}')` 报"关键字 SHIFT 无效"。
修饰键要用 `+` 前缀形式（如 `+{TAB}`），或直接用 `keybd_event`。

## 一句话总结

> 在 Windows PowerShell 5.1 上做自动化：
> **脚本纯 ASCII，数据走 curl，请求体走文件。**
> 这三条能消灭 90% 的"玄学报错"。