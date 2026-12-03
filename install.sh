#!/usr/bin/env bash
set -euo pipefail

REPO_RAW="${REPO_RAW:-https://raw.githubusercontent.com/fdoo24/xui-proxy-stack/main}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || pwd)"

WITH_BYEDPI=false
WITH_WARP=false
WITH_OPERA_EU=false
WITH_OPERA_AM=false
ENABLE_SNIFFING=false
ENABLE_WATCHDOG=false
ADD_UDP_RULES=false
WARP_PROTO="awg"

usage() {
  cat <<EOF
Usage: $0 [options]
  --profile ru         Enable ByeDPI + WARP (AWG) + Opera EU/AM + Watchdog + UDP/DNS rules
  --profile foreign    Enable WARP (WG) + Sniffing + Watchdog + UDP/DNS rules
  --with-byedpi        Install ByeDPI on 127.0.0.1:12800
  --with-warp          Install Warpscout on 127.0.0.1:12802 (implies --add-udp-rules)
  --with-opera-eu      Install Opera Proxy EU on 127.0.0.1:18080
  --with-opera-am      Install Opera Proxy AM on 127.0.0.1:18081
  --enable-sniffing    Enable sniffing on all 3X-UI inbounds
  --add-udp-rules      Add DNS (53->direct), QUIC (udp/443->blocked), and fallback UDP (udp->direct) rules
  --enable-watchdog    Install vpn-watchdog.py + 3-min systemd timer
EOF
}

if [[ $# -eq 0 ]]; then
  if [[ -t 0 ]]; then
    echo "Выберите профиль установки:"
    echo "  1) РФ-сервер (ByeDPI + WARP AWG + Opera EU/AM + Watchdog)"
    echo "  2) Зарубежный сервер (WARP WG + Sniffing + Watchdog)"
    read -rp "Введите номер [1-2]: " choice
    case "$choice" in
      1) set -- --profile ru ;;
      2) set -- --profile foreign ;;
      *) echo "Отмена."; exit 1 ;;
    esac
  else
    echo "Не переданы флаги (используйте --profile ru или --profile foreign)."
    usage
    exit 1
  fi
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      case "${2:-}" in
        ru)
          WITH_BYEDPI=true; WITH_WARP=true; ADD_UDP_RULES=true; WITH_OPERA_EU=true; WITH_OPERA_AM=true; ENABLE_WATCHDOG=true; WARP_PROTO="awg"
          ;;
        foreign)
          WITH_WARP=true; ADD_UDP_RULES=true; ENABLE_SNIFFING=true; ENABLE_WATCHDOG=true; WARP_PROTO="wg"
          ;;
        *) echo "Неизвестный профиль: ${2:-}"; exit 1 ;;
      esac
      shift 2
      ;;
    --with-byedpi) WITH_BYEDPI=true; shift ;;
    --with-warp) WITH_WARP=true; ADD_UDP_RULES=true; shift ;;
    --with-opera-eu) WITH_OPERA_EU=true; shift ;;
    --with-opera-am) WITH_OPERA_AM=true; shift ;;
    --enable-sniffing) ENABLE_SNIFFING=true; shift ;;
    --add-udp-rules) ADD_UDP_RULES=true; shift ;;
    --enable-watchdog) ENABLE_WATCHDOG=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Неизвестный флаг: $1"; usage; exit 1 ;;
  esac
done

# 1. Preflight checks
if [[ $EUID -ne 0 ]]; then
  echo "Ошибка: запустите скрипт от root (sudo)." >&2
  exit 1
fi

XUI_DB=""
for candidate in /etc/x-ui/x-ui.db /etc/3x-ui/x-ui.db /opt/3x-ui/db/x-ui.db; do
  if [[ -f "$candidate" ]]; then
    XUI_DB="$candidate"
    break
  fi
done
if [[ -z "$XUI_DB" ]]; then
  XUI_DB="$(find /etc /opt /usr/local /root -maxdepth 4 -name 'x-ui.db' 2>/dev/null | head -n 1 || true)"
fi

XUI_SERVICE=""
XUI_CONTAINER=""
for svc in x-ui 3x-ui; do
  if [[ -f "/etc/systemd/system/${svc}.service" ]] || [[ -f "/lib/systemd/system/${svc}.service" ]] || systemctl status "$svc" >/dev/null 2>&1; then
    XUI_SERVICE="$svc"
    break
  fi
done
if [[ -z "$XUI_SERVICE" ]] && command -v docker >/dev/null 2>&1; then
  XUI_CONTAINER="$(docker ps --format '{{.Names}}' 2>/dev/null | grep -iE 'x-ui|3x-ui' | head -n 1 || true)"
fi

if [[ -z "$XUI_DB" ]] || ([[ -z "$XUI_SERVICE" ]] && [[ -z "$XUI_CONTAINER" ]]); then
  echo "Ошибка: панель 3X-UI не обнаружена (db='${XUI_DB:-нет}', service='${XUI_SERVICE:-нет}', docker='${XUI_CONTAINER:-нет}')." >&2
  echo "Сначала установите 3X-UI, а затем запустите этот скрипт." >&2
  exit 1
fi

echo "[preflight] 3X-UI обнаружена (db=$XUI_DB, target=${XUI_SERVICE:-docker:$XUI_CONTAINER}). Проверка зависимостей..."
for cmd in curl python3 sqlite3 tar systemctl; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    apt-get update -qq && apt-get install -y -qq curl python3 sqlite3 tar psmisc
    break
  fi
done

ARCH_RAW="$(uname -m)"
case "$ARCH_RAW" in
  x86_64|amd64) ARCH="x86_64"; GO_ARCH="amd64" ;;
  aarch64|arm64) ARCH="aarch64"; GO_ARCH="arm64" ;;
  *) echo "Неподдерживаемая архитектура: $ARCH_RAW" >&2; exit 1 ;;
esac

fetch_repo_file() {
  local rel_path="$1"
  local dest="$2"
  if [[ -f "${SCRIPT_DIR}/${rel_path}" ]]; then
    cp "${SCRIPT_DIR}/${rel_path}" "$dest"
  else
    curl -fsSL "${REPO_RAW}/${rel_path}" -o "$dest"
  fi
}

# 2. ByeDPI
if [[ "$WITH_BYEDPI" == true ]]; then
  echo "[byedpi] Установка ciadpi..."
  BYEDPI_URL=$(curl -fsSL https://api.github.com/repos/hufrea/byedpi/releases/latest | grep -oE "https://[^\"]+${ARCH}[^\"]*\.tar\.gz" | head -n 1)
  if [[ -n "$BYEDPI_URL" ]]; then
    curl -fsSL "$BYEDPI_URL" -o /tmp/byedpi.tar.gz
    tar -xzf /tmp/byedpi.tar.gz -C /tmp
    CIADPI_FOUND=$(find /tmp -maxdepth 2 -type f -name "ciadpi*" | head -n 1)
    mv "$CIADPI_FOUND" /usr/local/bin/ciadpi
    chmod +x /usr/local/bin/ciadpi
    rm -f /tmp/byedpi.tar.gz
  fi
  fetch_repo_file "systemd/byedpi.service" /etc/systemd/system/byedpi.service
  systemctl daemon-reload
  systemctl enable --now byedpi.service
fi

# 3. Warpscout
if [[ "$WITH_WARP" == true ]]; then
  echo "[warp] Установка warpscout..."
  if [[ ! -x /usr/local/bin/warpscout ]]; then
    curl -fsSL https://raw.githubusercontent.com/vernette/warpscout/master/install.sh | sh
    if [[ -x /root/.local/bin/warpscout ]] && [[ ! -e /usr/local/bin/warpscout ]]; then
      ln -sf /root/.local/bin/warpscout /usr/local/bin/warpscout
    fi
  fi
  if [[ ! -f /root/warpscout-account.json ]]; then
    /usr/local/bin/warpscout register -a /root/warpscout-account.json
  fi
  echo "[warp] Поиск ближайшего и самого быстрого эндпоинта (${WARP_PROTO})..."
  BEST_EP=$(/usr/local/bin/warpscout scan -p "$WARP_PROTO" -P -plain -best -no-report -a /root/warpscout-account.json | tail -n 1 | tr -d '[:space:]')
  echo "[warp] Лучший эндпоинт: ${BEST_EP}"
  cat <<EOF >/etc/systemd/system/warpscout-socks.service
[Unit]
Description=Warpscout SOCKS5 Proxy (Cloudflare ${WARP_PROTO^^} Port 12802)
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/warpscout socks -e ${BEST_EP} -p ${WARP_PROTO} -l 127.0.0.1 -P 12802 -a /root/warpscout-account.json
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now warpscout-socks.service
fi

# 4. Opera Proxy
if [[ "$WITH_OPERA_EU" == true ]] || [[ "$WITH_OPERA_AM" == true ]]; then
  echo "[opera] Установка последнего opera-proxy..."
  OPERA_URL=$(curl -fsSL https://api.github.com/repos/Alexey71/opera-proxy/releases/latest | grep -oE "https://[^\"]+opera-proxy\.linux-${GO_ARCH}" | head -n 1)
  curl -fsSL "$OPERA_URL" -o /usr/local/bin/opera-proxy
  chmod +x /usr/local/bin/opera-proxy

  if [[ "$WITH_OPERA_EU" == true ]]; then
    mkdir -p /opt/opera-proxy
    fetch_repo_file "systemd/opera-proxy.service" /etc/systemd/system/opera-proxy.service
    systemctl daemon-reload
    systemctl enable --now opera-proxy.service
  fi
  if [[ "$WITH_OPERA_AM" == true ]]; then
    mkdir -p /opt/opera-proxy-am
    fetch_repo_file "systemd/opera-proxy-am.service" /etc/systemd/system/opera-proxy-am.service
    systemctl daemon-reload
    systemctl enable --now opera-proxy-am.service
  fi
fi

# 5. Configure 3X-UI
XUI_ARGS=()
[[ "$WITH_BYEDPI" == true ]] && XUI_ARGS+=(--add-byedpi)
[[ "$WITH_WARP" == true ]] && XUI_ARGS+=(--add-warp)
[[ "$WITH_OPERA_EU" == true ]] && XUI_ARGS+=(--add-opera-eu)
[[ "$WITH_OPERA_AM" == true ]] && XUI_ARGS+=(--add-opera-am)
[[ "$ENABLE_SNIFFING" == true ]] && XUI_ARGS+=(--enable-sniffing)
[[ "$ADD_UDP_RULES" == true ]] && XUI_ARGS+=(--add-udp-rules)

if [[ ${#XUI_ARGS[@]} -gt 0 ]]; then
  fetch_repo_file "scripts/configure_xui.py" /tmp/configure_xui.py
  python3 /tmp/configure_xui.py --db "$XUI_DB" "${XUI_ARGS[@]}"
  rm -f /tmp/configure_xui.py
  if [[ -n "$XUI_SERVICE" ]]; then
    systemctl restart "$XUI_SERVICE"
  elif [[ -n "$XUI_CONTAINER" ]]; then
    docker restart "$XUI_CONTAINER"
  fi
fi

# 6. Watchdog
if [[ "$ENABLE_WATCHDOG" == true ]]; then
  echo "[watchdog] Установка vpn-watchdog..."
  mkdir -p /opt/vpn-watchdog /var/lib/vpn-watchdog
  fetch_repo_file "watchdog/watchdog.py" /opt/vpn-watchdog/watchdog.py
  chmod +x /opt/vpn-watchdog/watchdog.py

  python3 -c "
import json
cfg = {
    'byedpi': {'enabled': '$WITH_BYEDPI' == 'true', 'service': 'byedpi.service', 'port': 12800, 'test_port': 12801},
    'warp': {'enabled': '$WITH_WARP' == 'true', 'service': 'warpscout-socks.service', 'port': 12802, 'proto': '$WARP_PROTO', 'account_file': '/root/warpscout-account.json'},
    'opera': {
        'enabled': ('$WITH_OPERA_EU' == 'true') or ('$WITH_OPERA_AM' == 'true'),
        'services': [
            *([{'service': 'opera-proxy.service', 'port': 18080, 'region': 'EU'}] if '$WITH_OPERA_EU' == 'true' else []),
            *([{'service': 'opera-proxy-am.service', 'port': 18081, 'region': 'AM'}] if '$WITH_OPERA_AM' == 'true' else [])
        ]
    },
    'xui': {'enabled': '$XUI_SERVICE' != '', 'db_path': '$XUI_DB', 'config_path': '/usr/local/x-ui/bin/config.json'}
}
with open('/opt/vpn-watchdog/config.json', 'w') as f:
    json.dump(cfg, f, indent=2)
"

  fetch_repo_file "systemd/vpn-watchdog.service" /etc/systemd/system/vpn-watchdog.service
  fetch_repo_file "systemd/vpn-watchdog.timer" /etc/systemd/system/vpn-watchdog.timer
  systemctl daemon-reload
  systemctl enable --now vpn-watchdog.timer
  echo "[health-check] Первичная проверка здоровья..."
  /usr/bin/python3 /opt/vpn-watchdog/watchdog.py || true
fi

echo ""
echo "=== Установка завершена ==="
[[ -n "$XUI_SERVICE" ]] && echo "$XUI_SERVICE: $(systemctl is-active "$XUI_SERVICE" || true)"
[[ -n "$XUI_CONTAINER" ]] && echo "docker ($XUI_CONTAINER): $(docker inspect -f '{{.State.Status}}' "$XUI_CONTAINER" 2>/dev/null || true)"
[[ "$WITH_BYEDPI" == true ]] && echo "byedpi (12800): $(systemctl is-active byedpi.service)"
[[ "$WITH_WARP" == true ]] && echo "warpscout-socks (12802): $(systemctl is-active warpscout-socks.service)"
[[ "$WITH_OPERA_EU" == true ]] && echo "opera-proxy EU (18080): $(systemctl is-active opera-proxy.service)"
[[ "$WITH_OPERA_AM" == true ]] && echo "opera-proxy-am AM (18081): $(systemctl is-active opera-proxy-am.service)"
[[ "$ENABLE_WATCHDOG" == true ]] && echo "vpn-watchdog.timer: $(systemctl is-active vpn-watchdog.timer)"
