# wsl-portproxy-update.ps1 — 让 Windows portproxy 始终指向当前的 WSL NAT 地址
#
# 为什么需要它：
#   WSL 用 nat 模式后，每次重启都会拿到新的 172.x 地址，
#   静态的 portproxy 规则会指向旧地址，表现为"服务突然连不上"。
#
# 部署注意（重要）：
#   必须以【交互式用户】身份运行计划任务，不能用 SYSTEM。
#   实测 SYSTEM 执行 wsl.exe 取不到发行版上下文，日志会显示：
#     cannot resolve WSL IP (got: ), skip
#
# 注册示例：
#   $act  = New-ScheduledTaskAction -Execute 'powershell.exe' `
#             -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File <本脚本>'
#   $t1   = New-ScheduledTaskTrigger -AtStartup
#   $t2   = New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)
#   $pr   = New-ScheduledTaskPrincipal -UserId '<user>' -LogonType Interactive -RunLevel Highest
#   Register-ScheduledTask -TaskName 'WSL-Portproxy-Update' `
#     -Action $act -Trigger @($t1,$t2) -Principal $pr -Force

# ============================== 配置区 ==============================
$distro = 'Ubuntu-24.04'
$logPath = 'C:\soft\wsl-portproxy.log'

# 监听端口 -> WSL 内的目标端口
# 注意：listen 不要和 WSL 里已绑定的端口相同，否则 portproxy 无法绑定（PIT-011）
$map = @(
  @{ listen = 18090; target = 8090 },   # IPTV 聚合器
  @{ listen = 18770; target = 8770 },   # 央视频
  @{ listen = 18095; target = 8095 },   # 浙江广电
  @{ listen = 2284;  target = 2283 },   # Immich
  @{ listen = 8123;  target = 8123 },   # HomeAssistant - keep the ORIGINAL port so
                                        # existing client bookmarks keep working
  @{ listen = 18123; target = 8123 }    # HomeAssistant - alternate port
)
# ====================================================================

$ErrorActionPreference = 'SilentlyContinue'

function Log($m) {
  $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
  Add-Content -Path $logPath -Value $line -Encoding UTF8
  $fi = Get-Item $logPath -ErrorAction SilentlyContinue
  if ($fi -and $fi.Length -gt 128KB) {
    Set-Content -Path $logPath -Value (Get-Content $logPath -Tail 800) -Encoding UTF8
  }
}

# --- 解析当前 WSL 地址 ---
$ip = $null
try {
  $out = & wsl -d $distro -e bash -c "ip -4 -br addr show eth0 | awk '{print `$3}' | cut -d/ -f1" 2>$null
  if ($out) { $ip = ($out | Select-Object -First 1).Trim() }
} catch { $ip = $null }

if (-not $ip -or $ip -notmatch '^\d+\.\d+\.\d+\.\d+$') {
  Log ("cannot resolve WSL IP (got: '" + $ip + "'), skip")
  exit 1
}

# --- 读现有规则 ---
$current = @{}
$show = & netsh interface portproxy show v4tov4 2>$null
foreach ($line in $show) {
  if ($line -match '^\s*(\S+)\s+(\d+)\s+(\S+)\s+(\d+)\s*$') {
    $current[[int]$Matches[2]] = @{ addr = $Matches[3]; port = [int]$Matches[4] }
  }
}

# --- 只在不一致时改写 ---
$changed = $false
foreach ($m in $map) {
  $cur = $current[$m.listen]
  if ($cur -and $cur.addr -eq $ip -and $cur.port -eq $m.target) { continue }

  & netsh interface portproxy delete v4tov4 listenport=$($m.listen) listenaddress=0.0.0.0 2>$null | Out-Null
  & netsh interface portproxy add v4tov4 listenport=$($m.listen) listenaddress=0.0.0.0 `
      connectport=$($m.target) connectaddress=$ip 2>$null | Out-Null
  Log ("updated " + $m.listen + " -> " + $ip + ":" + $m.target)
  $changed = $true
}

if ($changed) { Log 'portproxy updated' }
else { Log ("no change needed (wsl ip = " + $ip + ")") }