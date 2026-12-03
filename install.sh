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
XUI_MODE="auto"   # auto | only-outbounds | none
PROFILE_NAME="custom"
BEST_EP=""

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

usage() {
  cat <<EOF
Usage: $0 [options]
  --profile ru         Enable ByeDPI + WARP (AWG) + Opera EU/AM + Watchdog + UDP/DNS rules
  --profile foreign    Enable WARP (WG) + Sniffing + Watchdog + UDP/DNS rules
  --only-outbounds     Add only Outbounds to 3X-UI (do not touch routing rules or sniffing)
  --no-xui             Do not modify 3X-UI database at all (install services + watchdog only)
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
  if [[ -e /dev/tty ]]; then
    echo -e "${BOLD}=== Настройка установки xui-proxy-stack ===${NC}"
    echo "1) Выберите профиль служб:"
    echo "   1) РФ-сервер (ByeDPI + WARP AWG + Opera EU/AM + Watchdog)"
    echo "   2) Зарубежный сервер (WARP WG + Watchdog)"
    echo "   3) Только vpn-watchdog (если службы уже установлены)"
    read -rp "Введите номер [1-3]: " choice < /dev/tty
    case "$choice" in
      1)
        PROFILE_NAME="ru"
        WITH_BYEDPI=true; WITH_WARP=true; ADD_UDP_RULES=true; WITH_OPERA_EU=true; WITH_OPERA_AM=true; ENABLE_WATCHDOG=true; WARP_PROTO="awg"
        ;;
      2)
        PROFILE_NAME="foreign"
        WITH_WARP=true; ADD_UDP_RULES=true; ENABLE_SNIFFING=true; ENABLE_WATCHDOG=true; WARP_PROTO="wg"
        ;;
      3)
        PROFILE_NAME="watchdog-only"
        ENABLE_WATCHDOG=true
        ;;
      *) echo "Отмена."; exit 1 ;;
    esac

    echo ""
    echo "2) Что делать с базой 3X-UI (x-ui.db)?"
    echo "   1) Всё автоматически (добавить Outbounds + Sniffing + правила UDP/DNS)"
    echo "   2) Только Outbounds (не трогать текущие правила маршрутизации и Sniffing)"
    echo "   3) Не трогать 3X-UI (поставить только службы, в панель добавлю вручную)"
    read -rp "Введите номер [1-3]: " xui_choice < /dev/tty
    case "$xui_choice" in
      1) XUI_MODE="auto" ;;
      2) XUI_MODE="only-outbounds" ;;
      3) XUI_MODE="none" ;;
      *) echo "Отмена."; exit 1 ;;
    esac
  else
    echo "Не переданы флаги и нет интерактивного терминала (используйте --profile ru или --profile foreign)."
    usage
    exit 1
  fi
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --profile)
      PROFILE_NAME="${2:-}"
      case "$PROFILE_NAME" in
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
    --only-outbounds) XUI_MODE="only-outbounds"; shift ;;
    --no-xui) XUI_MODE="none"; shift ;;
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

echo -e "${CYAN}[preflight]${NC} 3X-UI обнаружена (db=${XUI_DB}, target=${XUI_SERVICE:-docker:$XUI_CONTAINER}). Проверка зависимостей..."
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
  echo -e "${CYAN}[byedpi]${NC} Установка ciadpi..."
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
  echo -e "${CYAN}[warp]${NC} Установка warpscout..."
  if [[ ! -x /usr/local/bin/warpscout ]]; then
    curl -fsSL https://raw.githubusercontent.com/vernette/warpscout/master/install.sh | sh
    if [[ -x /root/.local/bin/warpscout ]] && [[ ! -e /usr/local/bin/warpscout ]]; then
      ln -sf /root/.local/bin/warpscout /usr/local/bin/warpscout
    fi
  fi
  if [[ ! -f /root/warpscout-account.json ]]; then
    /usr/local/bin/warpscout register -a /root/warpscout-account.json
  fi
  echo -e "${CYAN}[warp]${NC} Поиск ближайшего и самого быстрого эндпоинта (${WARP_PROTO})..."
  BEST_EP=$(/usr/local/bin/warpscout scan -p "$WARP_PROTO" -P -plain -best -no-report -a /root/warpscout-account.json | tail -n 1 | tr -d '[:space:]')
  echo -e "${CYAN}[warp]${NC} Лучший эндпоинт: ${BEST_EP}"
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
  echo -e "${CYAN}[opera]${NC} Установка последнего opera-proxy..."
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
XUI_OUTPUT=""
if [[ "$XUI_MODE" != "none" ]]; then
  XUI_ARGS=()
  [[ "$WITH_BYEDPI" == true ]] && XUI_ARGS+=(--add-byedpi)
  [[ "$WITH_WARP" == true ]] && XUI_ARGS+=(--add-warp)
  [[ "$WITH_OPERA_EU" == true ]] && XUI_ARGS+=(--add-opera-eu)
  [[ "$WITH_OPERA_AM" == true ]] && XUI_ARGS+=(--add-opera-am)
  if [[ "$XUI_MODE" == "auto" ]]; then
    [[ "$ENABLE_SNIFFING" == true ]] && XUI_ARGS+=(--enable-sniffing)
    [[ "$ADD_UDP_RULES" == true ]] && XUI_ARGS+=(--add-udp-rules)
  fi

  if [[ ${#XUI_ARGS[@]} -gt 0 ]]; then
    fetch_repo_file "scripts/configure_xui.py" /tmp/configure_xui.py
    XUI_OUTPUT=$(python3 /tmp/configure_xui.py --db "$XUI_DB" "${XUI_ARGS[@]}")
    echo "$XUI_OUTPUT"
    rm -f /tmp/configure_xui.py
    if [[ -n "$XUI_SERVICE" ]]; then
      systemctl restart "$XUI_SERVICE"
    elif [[ -n "$XUI_CONTAINER" ]]; then
      docker restart "$XUI_CONTAINER" >/dev/null
    fi
  fi
else
  echo -e "${YELLOW}[xui]${NC} Режим --no-xui: база 3X-UI не изменялась."
fi

# 6. Watchdog
if [[ "$ENABLE_WATCHDOG" == true ]]; then
  echo -e "${CYAN}[watchdog]${NC} Установка vpn-watchdog..."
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
  /usr/bin/python3 /opt/vpn-watchdog/watchdog.py || true
fi

# 7. Final Smoke Checks & Informative Report
sleep 2
fmt_status() {
  if [[ "$1" == "active" || "$1" == "running" ]]; then
    echo -e "${GREEN}${1}${NC}"
  else
    echo -e "${RED}${1}${NC}"
  fi
}

echo ""
echo -e "${BOLD}======================================================================${NC}"
echo -e "${BOLD}  УСТАНОВКА ЗАВЕРШЕНА (профиль: ${PROFILE_NAME}, 3X-UI: ${XUI_MODE})${NC}"
echo -e "${BOLD}======================================================================${NC}"

echo -e "\n${BOLD}1. Службы и порты:${NC}"
if [[ -n "$XUI_SERVICE" ]]; then
  echo -e "  * ${XUI_SERVICE}: $(fmt_status "$(systemctl is-active "$XUI_SERVICE" || true)") (база: ${XUI_DB})"
elif [[ -n "$XUI_CONTAINER" ]]; then
  echo -e "  * docker (${XUI_CONTAINER}): $(fmt_status "$(docker inspect -f '{{.State.Status}}' "$XUI_CONTAINER" 2>/dev/null || true)") (база: ${XUI_DB})"
fi
[[ "$WITH_BYEDPI" == true ]] && echo -e "  * byedpi.service:          $(fmt_status "$(systemctl is-active byedpi.service || true)") -> socks5 127.0.0.1:12800"
[[ "$WITH_WARP" == true ]] && echo -e "  * warpscout-socks.service: $(fmt_status "$(systemctl is-active warpscout-socks.service || true)") -> socks5 127.0.0.1:12802 (${WARP_PROTO^^}, ${BEST_EP})"
[[ "$WITH_OPERA_EU" == true ]] && echo -e "  * opera-proxy.service:     $(fmt_status "$(systemctl is-active opera-proxy.service || true)") -> http   127.0.0.1:18080 (EU)"
[[ "$WITH_OPERA_AM" == true ]] && echo -e "  * opera-proxy-am.service:  $(fmt_status "$(systemctl is-active opera-proxy-am.service || true)") -> http   127.0.0.1:18081 (AM)"
[[ "$ENABLE_WATCHDOG" == true ]] && echo -e "  * vpn-watchdog.timer:      $(fmt_status "$(systemctl is-active vpn-watchdog.timer || true)") -> авто-проверка каждые 3 мин"

echo -e "\n${BOLD}2. Живые тесты (Smoke Checks):${NC}"
XRAY_BIN="$(find /usr/local/x-ui/bin /app/bin -maxdepth 2 -type f -name 'xray-linux-*' 2>/dev/null | head -n 1 || true)"
if [[ -n "$XRAY_BIN" ]] && [[ -f /usr/local/x-ui/bin/config.json ]]; then
  if "$XRAY_BIN" -test -c /usr/local/x-ui/bin/config.json >/dev/null 2>&1; then
    echo -e "  * Xray config test:        ${GREEN}OK${NC}"
  else
    echo -e "  * Xray config test:        ${RED}FAIL${NC} (проверьте $XRAY_BIN -test -c /usr/local/x-ui/bin/config.json)"
  fi
fi

if [[ "$WITH_BYEDPI" == true ]]; then
  BD_RES=$(curl -x socks5h://127.0.0.1:12800 -o /dev/null -s -m 6 -w "%{http_code} %{time_starttransfer}" https://www.youtube.com || echo "000 0")
  BD_CODE="${BD_RES%% *}"
  BD_TIME="${BD_RES##* }"
  if [[ "$BD_CODE" == "200" || "$BD_CODE" == "301" || "$BD_CODE" == "302" ]]; then
    echo -e "  * ByeDPI (12800 YouTube):  ${GREEN}OK${NC} (HTTP ${BD_CODE}, TTFB ${BD_TIME}s)"
  else
    echo -e "  * ByeDPI (12800 YouTube):  ${RED}FAIL${NC} (HTTP ${BD_CODE})"
  fi
fi

if [[ "$WITH_WARP" == true ]]; then
  WP_TRACE=$(curl -x socks5h://127.0.0.1:12802 -s -m 6 https://www.cloudflare.com/cdn-cgi/trace || true)
  if echo "$WP_TRACE" | grep -q "warp=on"; then
    WP_IP=$(echo "$WP_TRACE" | grep -m1 '^ip=' | cut -d= -f2)
    WP_COLO=$(echo "$WP_TRACE" | grep -m1 '^colo=' | cut -d= -f2)
    echo -e "  * WARP (12802):            ${GREEN}OK${NC} (warp=on, ip=${WP_IP}, colo=${WP_COLO})"
  else
    echo -e "  * WARP (12802):            ${RED}FAIL${NC}"
  fi
fi

if [[ "$WITH_OPERA_EU" == true ]]; then
  OE_TRACE=$(curl -x http://127.0.0.1:18080 -s -m 8 https://1.1.1.1/cdn-cgi/trace || true)
  if echo "$OE_TRACE" | grep -q "^ip="; then
    OE_IP=$(echo "$OE_TRACE" | grep -m1 '^ip=' | cut -d= -f2)
    OE_LOC=$(echo "$OE_TRACE" | grep -m1 '^loc=' | cut -d= -f2)
    echo -e "  * Opera EU (18080):        ${GREEN}OK${NC} (ip=${OE_IP}, loc=${OE_LOC})"
  else
    echo -e "  * Opera EU (18080):        ${YELLOW}WARN${NC} (не ответил за 8с — может восстанавливаться через watchdog)"
  fi
fi

if [[ "$WITH_OPERA_AM" == true ]]; then
  OA_TRACE=$(curl -x http://127.0.0.1:18081 -s -m 8 https://1.1.1.1/cdn-cgi/trace || true)
  if echo "$OA_TRACE" | grep -q "^ip="; then
    OA_IP=$(echo "$OA_TRACE" | grep -m1 '^ip=' | cut -d= -f2)
    OA_LOC=$(echo "$OA_TRACE" | grep -m1 '^loc=' | cut -d= -f2)
    echo -e "  * Opera AM (18081):        ${GREEN}OK${NC} (ip=${OA_IP}, loc=${OA_LOC})"
  else
    echo -e "  * Opera AM (18081):        ${YELLOW}WARN${NC} (не ответил за 8с)"
  fi
fi

echo -e "\n${BOLD}3. Изменения в 3X-UI:${NC}"
if [[ "$XUI_MODE" == "none" ]]; then
  echo "  * База 3X-UI не изменялась (--no-xui). Для ручного подключения в панели 3X-UI (Исходящие / Outbounds):"
  [[ "$WITH_BYEDPI" == true ]] && echo "    - byeDPI:        protocol=socks, address=127.0.0.1, port=12800"
  [[ "$WITH_WARP" == true ]] && echo "    - warp-awg-fast: protocol=socks, address=127.0.0.1, port=12802"
  [[ "$WITH_OPERA_EU" == true ]] && echo "    - opera-eu:      protocol=http,  address=127.0.0.1, port=18080"
  [[ "$WITH_OPERA_AM" == true ]] && echo "    - opera-am:      protocol=http,  address=127.0.0.1, port=18081"
else
  echo "$XUI_OUTPUT" | sed 's/^/  * /'
fi

echo -e "\n${BOLD}4. Что делать дальше в панели 3X-UI:${NC}"
echo "  1) Откройте веб-панель 3X-UI и нажмите F5, чтобы обновить интерфейс."
if [[ "$WITH_WARP" == true ]]; then
  echo "  2) Чтобы направить основной трафик через WARP — в Настройках Xray -> Исходящие перетащите 'warp-awg-fast' на 1-е место."
  if [[ "$XUI_MODE" != "auto" ]]; then
    echo "     Важно: если ставите 12802 первым, добавьте правила 'port 53 -> direct', 'udp/443 -> blocked' и 'udp -> direct' внизу!"
  fi
fi
if [[ "$WITH_BYEDPI" == true ]]; then
  echo "  3) В Правилах маршрутизации направьте 'geosite:youtube' -> 'byeDPI'."
fi
echo -e "\n${BOLD}Полезные команды:${NC}"
echo "  tail -f /var/log/vpn-watchdog.log"
echo "  cat /opt/vpn-watchdog/config.json"
echo -e "${BOLD}======================================================================${NC}"
