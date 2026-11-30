#!/usr/bin/env python3
import fcntl
import json
import logging
from logging.handlers import RotatingFileHandler
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
import urllib.request

CONFIG_FILE = "/opt/vpn-watchdog/config.json"
STATE_FILE = "/var/lib/vpn-watchdog/state.json"
LOG_FILE = "/var/log/vpn-watchdog.log"
LOCK_FILE = "/var/run/vpn-watchdog.lock"

BYEDPI_SERVICE_FILE = "/etc/systemd/system/byedpi.service"
BYEDPI_BIN = "/usr/local/bin/ciadpi"

WARP_SERVICE_FILE = "/etc/systemd/system/warpscout-socks.service"
WARP_BIN = "/usr/local/bin/warpscout"

OPERA_BIN = "/usr/local/bin/opera-proxy"

FAIL_THRESHOLD = 3
COOLDOWN_SEC = 7200  # 2 hours
OPERA_UPDATE_INTERVAL = 86400  # 24 hours

BYEDPI_STRATEGIES = [
    "-L 3 -b 65536 -o1 -s1+s -s2+s -s5+s -r-5+se",
    "-o1 -s1+s -s2+s -s5+s -r-5+se",
    "-Q orig -f-1 -t8 -r1+s",
    "-d1+s -r1+s",
    "-f-1 -t8 -r1+s",
    "-f-1 -t11 -r1+s",
    "-f-1 -n ??????.com -t8 -r1+s",
    "-q1 -s1+s -r1+s",
    "-s1+s -s2+s -r1+s",
]

os.makedirs(os.path.dirname(STATE_FILE), exist_ok=True)
logger = logging.getLogger("vpn-watchdog")
logger.setLevel(logging.INFO)
handler = RotatingFileHandler(LOG_FILE, maxBytes=5 * 1024 * 1024, backupCount=3)
handler.setFormatter(logging.Formatter("%(asctime)s [%(levelname)s] %(message)s"))
logger.addHandler(handler)
if sys.stdout.isatty():
    sh = logging.StreamHandler(sys.stdout)
    sh.setFormatter(logging.Formatter("%(asctime)s [%(levelname)s] %(message)s"))
    logger.addHandler(sh)


def run_cmd(cmd, timeout=30):
    return subprocess.run(
        cmd, shell=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=timeout
    )


def load_json(path, default):
    if os.path.exists(path):
        try:
            with open(path, "r") as f:
                return json.load(f)
        except Exception:
            pass
    return default


def save_json(path, data):
    with open(path, "w") as f:
        json.dump(data, f, indent=2)


def is_service_active(service_name):
    return run_cmd(f"systemctl is-active {service_name}").stdout.strip() == "active"


def restart_service(service_name):
    logger.warning(f"Restarting {service_name}...")
    run_cmd(f"systemctl restart {service_name}")
    time.sleep(3)
    active = is_service_active(service_name)
    logger.info(f"{service_name} active after restart: {active}")
    return active


def has_direct_internet():
    for url in ["https://1.1.1.1/cdn-cgi/trace", "https://ya.ru"]:
        res = run_cmd(f"curl -s -o /dev/null -m 5 -w '%{{http_code}}' {url}")
        if res.stdout.strip() in ("200", "301", "302"):
            return True
    return False


def curl_through_proxy(proxy_url, target_url, timeout=5):
    cmd = (
        f"curl -x {proxy_url} -o /dev/null -s -m {timeout} "
        f"-w '%{{http_code}} %{{time_starttransfer}}' '{target_url}'"
    )
    res = run_cmd(cmd, timeout=timeout + 2)
    parts = res.stdout.strip().split()
    if len(parts) == 2 and parts[0] in ("200", "204", "301", "302"):
        return True, float(parts[1])
    return False, 999.0


# ---------------- 1. BYEDPI ----------------
def check_byedpi_port(port):
    urls = [
        "https://www.youtube.com",
        "https://redirector.googlevideo.com/report_mapping",
    ]
    ok_count = 0
    ttfbs = []
    for u in urls:
        ok, ttfb = curl_through_proxy(f"socks5h://127.0.0.1:{port}", u, timeout=5)
        if ok:
            ok_count += 1
            ttfbs.append(ttfb)
    avg_ttfb = sum(ttfbs) / len(ttfbs) if ttfbs else 999.0
    return ok_count == len(urls), ok_count, avg_ttfb


def extract_byedpi_hosts():
    with open(BYEDPI_SERVICE_FILE, "r") as f:
        content = f.read()
    m = re.search(r'-H:"([^"]+)"', content)
    return m.group(1) if m else "youtube.com googlevideo.com ggpht.com ytimg.com googleapis.com googleusercontent.com"


def heal_byedpi(cfg, state):
    bcfg = cfg.get("byedpi", {})
    if not bcfg.get("enabled"):
        return
    svc = bcfg.get("service", "byedpi.service")
    port = bcfg.get("port", 12800)
    test_port = bcfg.get("test_port", 12801)

    if not is_service_active(svc):
        logger.warning(f"{svc} is not active.")
        restart_service(svc)

    ok, ok_cnt, ttfb = check_byedpi_port(port)
    if ok:
        if state["byedpi_fails"] > 0:
            logger.info(f"byedpi recovered (TTFB {ttfb*1000:.0f}ms).")
        state["byedpi_fails"] = 0
        return

    if not has_direct_internet():
        logger.warning("Direct internet check failed; skipping byedpi failover.")
        return

    state["byedpi_fails"] += 1
    logger.warning(f"byedpi check failed ({ok_cnt}/2 OK). Consecutive fails: {state['byedpi_fails']}")

    if state["byedpi_fails"] == 1:
        restart_service(svc)
        return

    if state["byedpi_fails"] < FAIL_THRESHOLD:
        return

    now = time.time()
    if now - state["byedpi_last_scan"] < COOLDOWN_SEC:
        logger.info("byedpi strategy search is in cooldown.")
        return

    state["byedpi_last_scan"] = now
    logger.warning(f"Starting ByeDPI strategy search on isolated port {test_port}...")
    hosts = extract_byedpi_hosts()
    best_flags = None
    best_score = (-1, 999.0)

    for flags in BYEDPI_STRATEGIES:
        run_cmd(f"fuser -k {test_port}/tcp >/dev/null 2>&1 || true")
        time.sleep(0.2)
        cmd = f'{BYEDPI_BIN} --ip 127.0.0.1 --port {test_port} -c 512 -Ku -a5 -An -H:"{hosts}" {flags}'
        proc = subprocess.Popen(cmd, shell=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(0.4)
        _, cnt, avg_t = check_byedpi_port(test_port)
        proc.terminate()
        run_cmd(f"fuser -k {test_port}/tcp >/dev/null 2>&1 || true")
        logger.info(f"  Tested [{flags}] -> {cnt}/2 OK, TTFB {avg_t*1000:.0f}ms")
        if cnt > best_score[0] or (cnt == best_score[0] and avg_t < best_score[1]):
            best_score = (cnt, avg_t)
            best_flags = flags

    if best_flags and best_score[0] > 0:
        logger.warning(f"Applying best ByeDPI strategy: {best_flags}")
        bak = BYEDPI_SERVICE_FILE + ".bak"
        shutil.copy2(BYEDPI_SERVICE_FILE, bak)
        with open(BYEDPI_SERVICE_FILE, "r") as f:
            svc_txt = f.read()
        new_exec = f'ExecStart={BYEDPI_BIN} --ip 127.0.0.1 --port {port} -c 512 -Ku -a5 -An -H:"{hosts}" {best_flags}'
        svc_new = re.sub(r"^ExecStart=.*$", new_exec, svc_txt, flags=re.MULTILINE)
        with open(BYEDPI_SERVICE_FILE, "w") as f:
            f.write(svc_new)
        run_cmd("systemctl daemon-reload")
        restart_service(svc)
        ok_after, _, _ = check_byedpi_port(port)
        if ok_after:
            logger.info("New ByeDPI strategy verified OK!")
            state["byedpi_fails"] = 0
        else:
            logger.error("New ByeDPI strategy failed verification! Rolling back...")
            shutil.copy2(bak, BYEDPI_SERVICE_FILE)
            run_cmd("systemctl daemon-reload")
            restart_service(svc)
    else:
        logger.error("No working ByeDPI strategy found during scan.")


# ---------------- 2. WARP ----------------
def check_warp(port):
    res = run_cmd(f"curl -x socks5h://127.0.0.1:{port} -s -m 5 https://www.cloudflare.com/cdn-cgi/trace")
    return "warp=on" in res.stdout


def heal_warp(cfg, state):
    wcfg = cfg.get("warp", {})
    if not wcfg.get("enabled"):
        return
    svc = wcfg.get("service", "warpscout-socks.service")
    port = wcfg.get("port", 12802)
    proto = wcfg.get("proto", "awg")
    account = wcfg.get("account_file", "/root/warpscout-account.json")

    if not is_service_active(svc):
        logger.warning(f"{svc} is not active.")
        restart_service(svc)

    if check_warp(port):
        if state["warp_fails"] > 0:
            logger.info(f"{svc} recovered.")
        state["warp_fails"] = 0
        return

    if not has_direct_internet():
        logger.warning("Direct internet check failed; skipping WARP failover.")
        return

    state["warp_fails"] += 1
    logger.warning(f"{svc} check failed. Consecutive fails: {state['warp_fails']}")

    if state["warp_fails"] == 1:
        restart_service(svc)
        return

    if state["warp_fails"] < FAIL_THRESHOLD:
        return

    now = time.time()
    if now - state["warp_last_scan"] < COOLDOWN_SEC:
        logger.info("WARP endpoint scan is in cooldown.")
        return

    state["warp_last_scan"] = now
    logger.warning(f"Scanning for fastest {proto.upper()} WARP endpoint...")
    scan_res = run_cmd(
        f"{WARP_BIN} scan -p {proto} -P -plain -best -no-report -a {account}",
        timeout=120,
    )
    new_ep = scan_res.stdout.strip().splitlines()[-1].strip() if scan_res.stdout.strip() else ""
    if re.match(r"^\d+\.\d+\.\d+\.\d+:\d+$", new_ep):
        logger.warning(f"Found new best WARP endpoint: {new_ep}")
        bak = WARP_SERVICE_FILE + ".bak"
        shutil.copy2(WARP_SERVICE_FILE, bak)
        with open(WARP_SERVICE_FILE, "r") as f:
            svc_txt = f.read()
        svc_new = re.sub(r"-e\s+\S+", f"-e {new_ep}", svc_txt)
        with open(WARP_SERVICE_FILE, "w") as f:
            f.write(svc_new)
        run_cmd("systemctl daemon-reload")
        restart_service(svc)
        if check_warp(port):
            logger.info("New WARP endpoint verified OK!")
            state["warp_fails"] = 0
        else:
            logger.error("New WARP endpoint failed verification! Rolling back...")
            shutil.copy2(bak, WARP_SERVICE_FILE)
            run_cmd("systemctl daemon-reload")
            restart_service(svc)
    else:
        logger.error(f"warpscout scan did not return valid endpoint: {scan_res.stdout} {scan_res.stderr}")


# ---------------- 3. OPERA PROXY ----------------
def check_and_update_opera(services, force=False, state=None):
    now = time.time()
    if not force and state and (now - state.get("opera_last_update_check", 0) < OPERA_UPDATE_INTERVAL):
        return
    if state is not None:
        state["opera_last_update_check"] = now

    try:
        cur_ver = run_cmd(f"{OPERA_BIN} -version").stdout.strip()
        req = urllib.request.Request(
            "https://api.github.com/repos/Alexey71/opera-proxy/releases/latest",
            headers={"User-Agent": "vpn-watchdog"},
        )
        with urllib.request.urlopen(req, timeout=10) as resp:
            data = json.loads(resp.read().decode())
        latest_ver = data.get("tag_name", "").strip()
        if not latest_ver or latest_ver == cur_ver:
            logger.info(f"opera-proxy is up to date ({cur_ver}).")
            return

        arch = "arm64" if os.uname().machine in ("aarch64", "arm64") else "amd64"
        asset_name = f"opera-proxy.linux-{arch}"
        dl_url = next((a.get("browser_download_url") for a in data.get("assets", []) if a.get("name") == asset_name), None)
        if not dl_url:
            return

        logger.warning(f"Updating opera-proxy {cur_ver} -> {latest_ver}...")
        tmp_bin = "/tmp/opera-proxy.new"
        run_cmd(f"curl -fsSL '{dl_url}' -o {tmp_bin} && chmod +x {tmp_bin}", timeout=60)
        if run_cmd(f"{tmp_bin} -version").returncode != 0:
            logger.error("Downloaded opera-proxy binary failed version check.")
            return

        shutil.copy2(OPERA_BIN, OPERA_BIN + ".bak")
        for item in services:
            run_cmd(f"systemctl stop {item['service']}")
        shutil.move(tmp_bin, OPERA_BIN)
        for item in services:
            run_cmd(f"systemctl start {item['service']}")
        time.sleep(4)
        logger.info(f"opera-proxy updated to {latest_ver}.")
    except Exception as e:
        logger.error(f"opera-proxy update check failed: {e}")


def heal_opera(cfg, state):
    ocfg = cfg.get("opera", {})
    if not ocfg.get("enabled"):
        return
    services = [s for s in ocfg.get("services", []) if os.path.exists(f"/etc/systemd/system/{s['service']}")]
    if not services:
        return

    all_failed = True
    for item in services:
        svc = item["service"]
        port = item["port"]
        region = item.get("region", "")
        if not is_service_active(svc):
            logger.warning(f"{svc} ({region}) is not active.")
            restart_service(svc)
        ok, _ = curl_through_proxy(f"http://127.0.0.1:{port}", "https://1.1.1.1/cdn-cgi/trace", timeout=8)
        if ok:
            all_failed = False
        else:
            logger.warning(f"{svc} ({region} :{port}) proxy check failed; restarting...")
            restart_service(svc)
            ok2, _ = curl_through_proxy(f"http://127.0.0.1:{port}", "https://1.1.1.1/cdn-cgi/trace", timeout=8)
            if ok2:
                all_failed = False

    check_and_update_opera(services, force=all_failed, state=state)


# ---------------- 4. 3X-UI HEALTH ----------------
def heal_xui(cfg):
    xcfg = cfg.get("xui", {})
    if not xcfg.get("enabled"):
        return
    db_path = xcfg.get("db_path", "/etc/x-ui/x-ui.db")
    if not is_service_active("x-ui"):
        logger.warning("x-ui service is not active; restarting...")
        restart_service("x-ui")
    if os.path.exists(db_path):
        try:
            conn = sqlite3.connect(db_path)
            res = conn.execute("PRAGMA integrity_check").fetchone()
            conn.close()
            if res and res[0] == "ok":
                good_path = db_path + ".good"
                if not os.path.exists(good_path) or (time.time() - os.path.getmtime(good_path) > 3600):
                    shutil.copy2(db_path, good_path)
        except Exception as e:
            logger.error(f"x-ui.db integrity check error: {e}")


def main():
    lock_fp = open(LOCK_FILE, "w")
    try:
        fcntl.flock(lock_fp, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        sys.exit(0)

    cfg = load_json(CONFIG_FILE, {})
    state = load_json(
        STATE_FILE,
        {"byedpi_fails": 0, "byedpi_last_scan": 0, "warp_fails": 0, "warp_last_scan": 0, "opera_last_update_check": 0},
    )
    try:
        heal_xui(cfg)
        heal_byedpi(cfg, state)
        heal_warp(cfg, state)
        heal_opera(cfg, state)
    finally:
        save_json(STATE_FILE, state)
        fcntl.flock(lock_fp, fcntl.LOCK_UN)
        lock_fp.close()


if __name__ == "__main__":
    main()
