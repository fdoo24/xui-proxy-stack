# xui-proxy-stack

Автоматическая установка, интеграция с **3X-UI (Xray)** и система самовосстановления (`vpn-watchdog`) для вспомогательных прокси-туннелей:

* **ByeDPI (`ciadpi`)** — SOCKS5 на `127.0.0.1:12800` для обхода ТСПУ (YouTube / GoogleVideo / Cloudflare).
* **Warpscout (`warpscout`)** — SOCKS5 на `127.0.0.1:12802` через AmneziaWG / WireGuard с авто-поиском ближайшего и самого быстрого эндпоинта Cloudflare.
* **Opera Proxy (`opera-proxy`)** — HTTP-прокси `EU` (`127.0.0.1:18080`) и `AM` (`127.0.0.1:18081`) с автообновлением бинарника с GitHub.
* **VPN Watchdog (`watchdog.py`)** — systemd-таймер (каждые 3 минуты), который проверяет здоровье служб и туннелей, автоматически переподбирает рабочие стратегии ByeDPI и эндпоинты WARP, обновляет Opera Proxy и следит за целостностью `x-ui.db`.

---

## Требования

* Ubuntu / Debian (x86_64 или arm64) с `systemd`.
* **Уже установленная панель 3X-UI** (`/etc/x-ui/x-ui.db` и служба `x-ui`). Установщик проверяет её наличие перед началом работы и делает автоматический бэкап базы.

---

## Быстрая установка одной командой

```bash
curl -fsSL https://raw.githubusercontent.com/fdoo24/xui-proxy-stack/main/install.sh | sudo bash
```

Или с явным выбором профиля без интерактивного меню:

```bash
# Профиль для РФ-сервера (ByeDPI + WARP AWG + Opera EU/AM + Watchdog)
curl -fsSL https://raw.githubusercontent.com/fdoo24/xui-proxy-stack/main/install.sh | sudo bash -s -- --profile ru

# Профиль для зарубежного сервера (Warpscout + Sniffing на инбаундах + Watchdog)
curl -fsSL https://raw.githubusercontent.com/fdoo24/xui-proxy-stack/main/install.sh | sudo bash -s -- --profile foreign
```

### Доступные флаги `install.sh`
* `--profile ru` — включает `--with-byedpi --with-warp --with-opera-eu --with-opera-am --enable-watchdog`
* `--profile foreign` — включает `--with-warp --enable-sniffing --enable-watchdog`
* `--with-byedpi` — установить и запустить `byedpi.service` (`127.0.0.1:12800`) + outbound `byeDPI`
* `--with-warp` — установить `warpscout`, зарегистрировать аккаунт, найти быстрейший эндпоинт и запустить `warpscout-socks.service` (`127.0.0.1:12802`) + outbound `warp-awg-fast`
* `--with-opera-eu` — установить `opera-proxy` и запустить EU на `127.0.0.1:18080` + outbound `opera-eu`
* `--with-opera-am` — установить `opera-proxy` и запустить AM (Америка) на `127.0.0.1:18081` + outbound `opera-am`
* `--enable-sniffing` — включить `sniffing` (`http`, `tls`, `quic`, `fakedns`) на всех пользовательских инбаундах 3X-UI
* `--enable-watchdog` — установить `/opt/vpn-watchdog/watchdog.py` и таймер `vpn-watchdog.timer`

---

## Что происходит при установке

1. Проверяется наличие 3X-UI (`/etc/x-ui/x-ui.db` и служба `x-ui`).
2. Скачиваются последние релизы выбранных бинарников с GitHub (`hufrea/byedpi`, `vernette/warpscout`, `Alexey71/opera-proxy`).
3. Создаются и запускаются соответствующие systemd-службы.
4. Скрипт `scripts/configure_xui.py` делает бэкап `/etc/x-ui/x-ui.db.bak-*`, добавляет недостающие `outbounds` в `xrayTemplateConfig` (без дубликатов) и перезапускает `x-ui`.
5. Запускается первичная проверка здоровья всех служб через `watchdog.py`.

---

## Управление и диагностика

```bash
# Статус всех служб
systemctl status x-ui byedpi warpscout-socks opera-proxy opera-proxy-am vpn-watchdog.timer

# Логи авто-доктора
tail -f /var/log/vpn-watchdog.log

# Ручной запуск проверки здоровья
sudo python3 /opt/vpn-watchdog/watchdog.py

# Конфиг watchdog (включение/выключение модулей)
cat /opt/vpn-watchdog/config.json
```
