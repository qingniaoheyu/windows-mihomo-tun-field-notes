"""
Mihomo 日本节点测速选择器
- 对「日本-自动」组内的每个日本节点测：延迟、稳定性(连续成功)、下载带宽
- 按带宽打分，稳定性失败的节点淘汰
- 把最优节点通过 mihomo API 切到「日本-自动」组
"""
import json
import subprocess
import sys
import time
import urllib.request
import urllib.parse
import datetime
import os

API = "http://127.0.0.1:9091"
MIXED = "http://127.0.0.1:7892"      # 用于实际下载测速
GROUP = "日本-自动"
LOG = os.path.join(os.path.dirname(os.path.abspath(__file__)), "speed_select.log")
# 测速目标的静态小文件（1MB 左右，走代理）
SPEED_URL = "https://speed.cloudflare.com/__down?bytes=1500000"
DELAY_URL = "http://www.gstatic.com/generate_204"
# 每个节点：延迟测 3 次 + 下载 1 次
DELAY_TRIES = 3
SPEED_TIMEOUT = 20
# 稳定性：延迟 3 次里至少成功 2 次才认为可用；连续失败直接淘汰


def api_get(path):
    with urllib.request.urlopen(API + path, timeout=10) as r:
        return json.loads(r.read().decode("utf-8"))


def log(msg):
    try:
        line = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S ") + str(msg)
        print(line)
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except Exception:
        pass


def api_put(path, obj):
    data = json.dumps(obj).encode("utf-8")
    req = urllib.request.Request(API + path, data=data, method="PUT",
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as r:
        return r.status


def get_group_members(group):
    u = urllib.parse.quote(group, safe="")
    j = api_get("/proxies/" + u)
    return [n for n in j.get("all", []) if "JP日本" in n]


def node_delay(name):
    """用 mihomo delay API 测单节点延迟，返回 ms 或 None"""
    u = "/proxies/" + urllib.parse.quote(name, safe="") + "/delay?timeout=5000&url=" + urllib.parse.quote(DELAY_URL, safe="")
    try:
        j = api_get(u)
        return j.get("delay")
    except Exception:
        return None


def select_node(name):
    u = "/proxies/" + urllib.parse.quote(GROUP, safe="")
    try:
        api_put(u, {"name": name})
        return True
    except Exception:
        return False


def speed_test():
    """经 7892 代理下载小文件，返回 KB/s 或 0"""
    try:
        out = subprocess.run(
            ["curl", "-s", "-o", "NUL", "-x", MIXED, "-w", "%{speed_download}",
             "--max-time", str(SPEED_TIMEOUT), SPEED_URL],
            capture_output=True, timeout=SPEED_TIMEOUT + 5)
        txt = out.stdout.decode("utf-8", "ignore").strip()
        return float(txt) / 1024.0 if txt else 0.0
    except Exception:
        return 0.0


def main():
    members = get_group_members(GROUP)
    if not members:
        print("没有日本节点成员")
        return 1

    results = []
    log("===== 开始日本节点测速选择 =====")
    # 逐个切换节点，测延迟+带宽
    for name in members:
        # 先切到该节点，后续延迟/下载都走它
        if not select_node(name):
            continue
        time.sleep(0.3)
        delays = [node_delay(name) for _ in range(DELAY_TRIES)]
        ok_delays = [d for d in delays if d]
        stab = len(ok_delays) / float(DELAY_TRIES)
        speed = speed_test()
        avg_delay = sum(ok_delays) / len(ok_delays) if ok_delays else 99999
        results.append({
            "name": name, "stab": stab, "delay": avg_delay, "speed": speed
        })

    # 打分：稳定性 >= 0.6 且带宽 > 0 才参与；按带宽降序，延迟做次要
    usable = [r for r in results if r["stab"] >= 0.6 and r["speed"] > 0]
    if not usable:
        log("没有可用日本节点，保持原状")
        for r in results:
            log("  %-30s stab=%.0f%% delay=%.0fms speed=%.0fKB/s" % (
                r["name"], r["stab"]*100, r["delay"], r["speed"]))
        return 1

    # 带宽为主（占90%），延迟小幅加分（占10%）
    for r in usable:
        r["score"] = r["speed"] * 0.9 - (r["delay"] / 100.0) * 1.0

    usable.sort(key=lambda r: r["score"], reverse=True)
    best = usable[0]

    log("=== 日本节点测速结果 ===")
    for r in results:
        tag = "  " if r is not best else "=>"
        log("%s %-30s stab=%3.0f%% delay=%4.0fms speed=%5.0fKB/s score=%7.1f" % (
            tag, r["name"], r["stab"]*100, r["delay"], r["speed"],
            r.get("score", -1)))

    # 应用最优
    if select_node(best["name"]):
        log("已选择: " + best["name"])
    else:
        log("切换失败")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
