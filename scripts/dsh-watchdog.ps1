# dsh-watchdog.ps1 — 断网自动恢复守护
#
# 为什么需要它：
#   TUN 类代理一旦出错（自环、路由错乱、核心退出），表现是"整机断网"，
#   而且必须有人手动去禁用 TUN 网卡才能恢复。
#   这个脚本常驻运行，检测到"网络不通 + 代理在跑"就自动拆除代理组件，
#   保证不把机器留在断网状态。
#
# 设计要点：
#   1. 快速探测：用 TCP 连接而不是 Test-NetConnection / ping（后者慢且依赖 ICMP）
#   2. 两次连续失败才动作，避免瞬时抖动误伤
#   3. 恢复动作按顺序：停服务 → 停进程 → 禁用 TUN 网卡 → 清黑洞路由
#                    → 关转发 → 恢复 DNS → 关系统代理 → 刷新 DNS
#   4. 纯 ASCII（PS 5.1 解析无 BOM UTF-8 会失败）
#
# 注册示例（SYSTEM，开机常驻）：
#   $act = New-ScheduledTaskAction -Execute 'powershell.exe' `
#            -Argument '-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File <本脚本>'
#   $trg = New-ScheduledTaskTrigger -AtStartup
#   $pr  = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
#   Register-ScheduledTask -TaskName 'Proxy-Watchdog' -Action $act -Trigger $trg -Principal $pr -Force

# ============================== 配置区 ==============================
$serviceName = '<YOUR-PROXY-SERVICE-NAME>'    # NSSM 服务名
$coreExe     = '<your-core>.exe'              # 核心进程名
$nic         = '<physical-nic-name>'          # 物理网卡名
$tunMatch    = 'Meta|Wintun'                  # TUN 网卡 InterfaceDescription 匹配
$dnsServers  = @('<host-ip>', '223.5.5.5')    # 恢复后的 DNS
$logPath     = 'C:\soft\proxy-watchdog.log'
$checkSec    = 30                             # 检测间隔
$rearmDelaySec = 60                           # 恢复后多久尝试重新拉起代理
$maxDisarmsInWindow = 3                       # 窗口内最多拆几次
$disarmWindowMin = 10                         # 退避统计窗口
$cooldownMin = 30                             # 超过次数后冷却多久再试
# ====================================================================

$ErrorActionPreference = 'SilentlyContinue'

# ---- single instance guard ----
$createdNew = $false
$script:mutex = New-Object System.Threading.Mutex($true, ('Global\Proxy-Watchdog-' + $serviceName), [ref]$createdNew)
if (-not $createdNew) { exit 0 }

function Log($m) {
  $line = "{0}  {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m
  Add-Content -Path $logPath -Value $line -Encoding UTF8
  $fi = Get-Item $logPath -ErrorAction SilentlyContinue
  if ($fi -and $fi.Length -gt 512KB) {
    Set-Content -Path $logPath -Value (Get-Content $logPath -Tail 2000) -Encoding UTF8
  }
}

# 快速 TCP 探测（无 DNS、无 ICMP）
function Test-Tcp($ip, $port, $ms) {
  $c = New-Object System.Net.Sockets.TcpClient
  try {
    $ar = $c.BeginConnect($ip, $port, $null, $null)
    if ($ar.AsyncWaitHandle.WaitOne($ms)) { return $c.Connected }
    return $false
  } catch { return $false } finally { $c.Close() }
}

function Test-NetAll {
  if (-not (Test-Tcp '<gateway-ip>' 80 1500)) { return $false }      # 网关
  if (-not (Test-Tcp '<public-dns-ip>' 53 1500)) { return $false }   # 外网 DNS
  $resolved = $false
  try { $null = [System.Net.Dns]::GetHostAddresses('www.baidu.com'); $resolved = $true } catch { $resolved = $false }
  if (-not $resolved) { return $false }
  try {
    $r = Invoke-WebRequest 'http://www.baidu.com/' -TimeoutSec 6 -UseBasicParsing
    if ($r.StatusCode -ne 200) { return $false }
  } catch { return $false }
  return $true
}

function Clean-Blackhole {
  $dead = Get-NetRoute -AddressFamily IPv4 |
    Where-Object { $_.NextHop -like '198.18.*' -and $_.DestinationPrefix -notmatch '^(198\.18|255\.)' }
  $n = 0
  foreach ($r in $dead) {
    Remove-NetRoute -DestinationPrefix $r.DestinationPrefix -NextHop $r.NextHop -Confirm:$false
    $n++
  }
  return $n
}

function Disarm-Proxy($reason) {
  Log ("[RECOVER] reason=" + $reason)

  # 1) 停服务 + 停进程
  & sc.exe stop $serviceName 2>$null | Out-Null
  Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($coreExe)) |
    Stop-Process -Force -EA SilentlyContinue
  Start-Sleep -Seconds 2

  # 2) 禁用 TUN 网卡（这就是需要人工做的那一步，这里自动化）
  $tun = Get-NetAdapter | Where-Object { $_.InterfaceDescription -match $tunMatch -and $_.Status -eq 'Up' }
  foreach ($t in $tun) {
    Log ("[RECOVER] disabling adapter: " + $t.Name)
    Disable-NetAdapter -Name $t.Name -Confirm:$false -EA SilentlyContinue
  }
  Start-Sleep -Seconds 1

  # 3) 清黑洞路由
  $c = Clean-Blackhole
  if ($c -gt 0) { Log ("[RECOVER] removed blackhole routes: " + $c) }

  # 4) 确保转发关闭
  Set-NetIPInterface -InterfaceAlias $nic -AddressFamily IPv4 -Forwarding Disabled -PolicyStore ActiveStore -EA SilentlyContinue
  Set-NetIPInterface -InterfaceAlias $nic -AddressFamily IPv6 -Forwarding Disabled -PolicyStore ActiveStore -EA SilentlyContinue

  # 5) 恢复 DNS
  Set-DnsClientServerAddress -InterfaceAlias $nic -ServerAddresses $dnsServers -EA SilentlyContinue

  # 6) 关掉系统代理（保证能直连，避免再次被死代理挡住）
  $ie = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
  if ($ie.ProxyEnable -eq 1) {
    Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -Name ProxyEnable -Value 0
    Log '[RECOVER] system proxy disabled'
  }

  # 7) 刷 DNS 缓存
  & ipconfig /flushdns | Out-Null

  Start-Sleep -Seconds 3
  $ok = Test-NetAll
  Log ("[RECOVER] network after recovery: " + $(if ($ok) { 'OK' } else { 'STILL DOWN' }))
  return $ok
}

function Rearm-Proxy {
  # Bring back the TUN adapter(s) disabled during disarm, then start the service.
  $dis = Get-NetAdapter | Where-Object { $_.InterfaceDescription -match $tunMatch -and $_.Status -eq 'Disabled' }
  foreach ($d in $dis) {
    Log ("[REARM] enabling adapter: " + $d.Name)
    Enable-NetAdapter -Name $d.Name -Confirm:$false -EA SilentlyContinue
  }
  & sc.exe start $serviceName 2>$null | Out-Null
  Log '[REARM] proxy restart requested after recovery'
}

Log '===== watchdog started ====='
$consecutiveFail = 0
$pendingRearmAt = $null
$disarmTimes = @()

while ($true) {
  # ---- phase 1: delayed re-arm after a recovery ----
  if ($pendingRearmAt -and (Get-Date) -ge $pendingRearmAt) {
    $pendingRearmAt = $null
    $recent = @($disarmTimes | Where-Object { $_ -gt (Get-Date).AddMinutes(-$disarmWindowMin) })
    if ($recent.Count -ge $maxDisarmsInWindow) {
      Log ('[REARM] skipped: ' + $recent.Count + ' disarms in last ' + $disarmWindowMin + 'min; next attempt in ' + $cooldownMin + 'min')
      $pendingRearmAt = (Get-Date).AddMinutes($cooldownMin)
    } else {
      Rearm-Proxy
      Start-Sleep -Seconds 8
    }
  }

  $proc = Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($coreExe)) -EA SilentlyContinue
  $tun  = Get-NetAdapter | Where-Object { $_.InterfaceDescription -match $tunMatch -and $_.Status -eq 'Up' }
  $net  = Test-NetAll

  if (-not $net) {
    $consecutiveFail++
    Log ("[WARN] DOWN n=" + $consecutiveFail + " core=" + [bool]$proc + " tun=" + [bool]$tun)

    # 只在"代理参与"时才动作，避免和无关的网络故障打架
    if ($consecutiveFail -ge 2 -and ($proc -or $tun)) {
      $r = Disarm-Proxy 'network down with proxy active'
      $consecutiveFail = 0
      # Always schedule a re-arm after the watchdog itself disarmed the proxy.
      # Do NOT gate this on $r: the post-disarm probe is often still false for
      # a few seconds, and gating on it left the proxy stopped forever after a
      # transient outage (PIT-032, 2026-12-21 17:07).
      $disarmTimes = @($disarmTimes | Where-Object { $_ -gt (Get-Date).AddHours(-1) })
      $disarmTimes += (Get-Date)
      $pendingRearmAt = (Get-Date).AddSeconds($rearmDelaySec)
      Log ('[WATCHDOG] disarm complete (net_ok=' + $r + '); proxy re-arm scheduled in ' + $rearmDelaySec + 's')
    }
  } else {
    if ($consecutiveFail -gt 0) { Log ("[INFO] back UP (was " + $consecutiveFail + "x)") }
    $consecutiveFail = 0
  }

  Start-Sleep -Seconds $checkSec
}