# node-bench.ps1 — 每日实测吞吐量，选出真正最快的节点
#
# 为什么需要它：
#   mihomo 的 url-test 只测"延迟"，而延迟与带宽经常倒挂（432ms/0.78Mbps 优于 1284ms/1.04Mbps）。
#   加上 mihomo 本身的组切换 bug（#1758 / #2191），自动选点不可靠。
#   所以这里直接测"下载了多少字节 / 花了多少秒"，用真实吞吐量排序。
#
# 设计要点（都是踩过的坑）：
#   1. 不用 %{speed_download}（超时会返回 0），用实际文件大小 / 实际耗时
#   2. 不用 Invoke-RestMethod 读 API JSON（PS 5.1 会把中文节点名解码成乱码），
#      改用 curl.exe 取原始字节，管道按 UTF-8 解码
#   3. 切换节点时，body 写入无 BOM 的 UTF-8 文件，再用 --data-binary 发送
#   4. 切换后必须验证，验证失败要回滚到自动组
#   5. 脚本保持纯 ASCII（PS 5.1 解析无 BOM UTF-8 会出错）
#
# 使用：注册为计划任务，每天执行一次（例如 04:00）

# ============================== 配置区 ==============================
$api        = 'http://127.0.0.1:9091'                       # mihomo external-controller
$proxy      = 'http://127.0.0.1:7892'                       # mixed-port
$groupName  = '<YOUR-MAIN-SELECTOR-NAME>'                   # 要切换的 selector 组名（中文可用）
$autoGroup  = '<YOUR-AUTO-GROUP-NAME>'                      # 回滚目标（url-test 组名）
$nodeType   = 'Vless'                                       # 参与测速的节点 type
$testUrl    = 'https://speed.cloudflare.com/__down?bytes=6000000'
$logPath    = 'C:\soft\node-bench.log'
$workDir    = 'C:\soft\bench'
$minMbps = 0.05                                           # 低于此值不切换
# ====================================================================

$ErrorActionPreference = 'SilentlyContinue'
New-Item -ItemType Directory -Force -Path $workDir | Out-Null
$bodyFile = Join-Path $workDir 'body.json'
$groupEsc = [System.Uri]::EscapeDataString($groupName)

function Log($m) {
  $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
  Add-Content -Path $logPath -Value $line -Encoding UTF8
  $fi = Get-Item $logPath -ErrorAction SilentlyContinue
  if ($fi -and $fi.Length -gt 256KB) {
    Set-Content -Path $logPath -Value (Get-Content $logPath -Tail 1500) -Encoding UTF8
  }
}

# 用 curl 下载 JSON 到文件，再按 UTF-8 读取。
# 不要用管道 + Out-String：SYSTEM 计划任务下控制台代码页会把中文/emoji 名解坏，
# ConvertFrom-Json 失败后会变成 0 个节点（实测 2026-12-14 起每天如此）。
function Get-ProxiesJson {
  $apiFile = Join-Path $workDir 'api.json'
  Remove-Item $apiFile -Force -ErrorAction SilentlyContinue
  & curl.exe -s -m 25 -o $apiFile "$api/proxies" 2>$null | Out-Null
  if (-not (Test-Path $apiFile)) { return $null }
  if ((Get-Item $apiFile).Length -lt 100) { return $null }
  $raw = Get-Content -Path $apiFile -Raw -Encoding UTF8
  if (-not $raw) { return $null }
  try { return ($raw | ConvertFrom-Json) } catch { return $null }
}

function Set-Node([string]$name) {
  $json = @{ name = $name } | ConvertTo-Json -Compress
  [IO.File]::WriteAllText($bodyFile, $json, (New-Object System.Text.UTF8Encoding($false)))
  & curl.exe -s -m 8 -X PUT -H 'Content-Type: application/json' `
    --data-binary "@$bodyFile" "$api/proxies/$groupEsc" 2>$null | Out-Null
  Start-Sleep -Milliseconds 600
}

function Measure-Node([string]$name) {
  Set-Node $name
  Start-Sleep -Milliseconds 700
  $tmp = Join-Path $workDir ("t_" + [guid]::NewGuid().ToString('N').Substring(0,6) + '.bin')
  $sw  = [Diagnostics.Stopwatch]::StartNew()
  & curl.exe -s -o $tmp -m 12 -x $proxy $testUrl 2>$null | Out-Null
  $sw.Stop()
  $size = 0
  if (Test-Path $tmp) { $size = (Get-Item $tmp).Length; Remove-Item $tmp -Force -EA SilentlyContinue }
  if ($size -gt 80000 -and $sw.Elapsed.TotalSeconds -gt 0) {
    return [math]::Round($size * 8 / $sw.Elapsed.TotalSeconds / 1MB, 2)
  }
  return 0
}

Log '===== node benchmark start ====='

# --- 门禁：代理本身要能用，否则测出来全是 0 ---
$probe = & curl.exe -s -o NUL -w '%{http_code}' -m 10 -x $proxy 'http://www.gstatic.com/generate_204' 2>$null
if ($probe -ne '204') { Log ("proxy unhealthy (http=$probe), abort"); exit 1 }

# --- 取节点列表 ---
$all = Get-ProxiesJson
if (-not $all) { Log 'cannot read /proxies, abort'; exit 1 }
$nodes = @()
foreach ($p in $all.proxies.PSObject.Properties) {
  if ($p.Value.type -eq $nodeType) { $nodes += $p.Name }
}
Log ("nodes to benchmark: " + $nodes.Count)
if ($nodes.Count -eq 0) { Log 'no nodes found, abort'; exit 1 }

# --- 逐个测吞吐 ---
$results = @()
foreach ($n in $nodes) {
  $mbps = Measure-Node $n
  $results += [pscustomobject]@{ Node = $n; Mbps = $mbps }
  Log ("  " + $n + " = " + $mbps)
}

# --- 选优 ---
$top = $results | Sort-Object Mbps -Descending | Select-Object -First 3
Log '--- top 3 ---'
foreach ($t in $top) { Log ("  " + $t.Node + " : " + $t.Mbps + " Mbps") }

$win = $top[0]
if ($win.Mbps -le $minMbps) {
  Log ("best too slow (" + $win.Mbps + "), revert to auto group")
  Set-Node $autoGroup
  Log '===== done (fallback to auto) ====='
  exit 1
}

Set-Node $win.Node
Start-Sleep 2
$chk = & curl.exe -s -o NUL -w '%{http_code}' -m 12 -x $proxy 'http://www.gstatic.com/generate_204' 2>$null
if ($chk -eq '204') {
  Log ("SELECTED: " + $win.Node + " (" + $win.Mbps + " Mbps), verify=" + $chk)
} else {
  Log ("post-switch verify failed (http=$chk), revert to auto group")
  Set-Node $autoGroup
}
Log '===== done ====='