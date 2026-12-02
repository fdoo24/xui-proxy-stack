#!/usr/bin/env python3
import argparse
import json
import os
import shutil
import sqlite3
import sys
import time


def main():
    parser = argparse.ArgumentParser(description="Configure 3X-UI x-ui.db outbounds and sniffing safely.")
    parser.add_argument("--db", default="/etc/x-ui/x-ui.db", help="Path to x-ui.db")
    parser.add_argument("--add-byedpi", action="store_true", help="Add byeDPI socks outbound (127.0.0.1:12800)")
    parser.add_argument("--add-warp", action="store_true", help="Add warp-awg-fast socks outbound (127.0.0.1:12802)")
    parser.add_argument("--add-opera-eu", action="store_true", help="Add opera-eu http outbound (127.0.0.1:18080)")
    parser.add_argument("--add-opera-am", action="store_true", help="Add opera-am http outbound (127.0.0.1:18081)")
    parser.add_argument("--enable-sniffing", action="store_true", help="Enable sniffing on all user inbounds")
    parser.add_argument("--add-udp-rules", action="store_true", help="Add DNS (53->direct), QUIC (udp/443->blocked), and fallback UDP (udp->direct) rules for warpscout SOCKS5")
    args = parser.parse_args()

    if not os.path.exists(args.db):
        print(f"ERROR: 3X-UI database not found at {args.db}", file=sys.stderr)
        sys.exit(1)

    bak = f"{args.db}.bak-{int(time.time())}"
    shutil.copy2(args.db, bak)
    print(f"[xui] Backup created: {bak}")

    conn = sqlite3.connect(args.db)
    cur = conn.cursor()

    if args.enable_sniffing:
        cur.execute("SELECT id, sniffing FROM inbounds")
        rows = cur.fetchall()
        updated = 0
        for ib_id, sniff_raw in rows:
            try:
                sniff = json.loads(sniff_raw) if sniff_raw else {}
            except Exception:
                sniff = {}
            if not sniff.get("enabled"):
                sniff["enabled"] = True
                sniff.setdefault("destOverride", ["http", "tls", "quic", "fakedns"])
                sniff.setdefault("metadataOnly", False)
                sniff.setdefault("routeOnly", False)
                cur.execute("UPDATE inbounds SET sniffing = ? WHERE id = ?", (json.dumps(sniff), ib_id))
                updated += 1
        print(f"[xui] Enabled sniffing on {updated}/{len(rows)} inbounds.")

    to_add = []
    if args.add_byedpi:
        to_add.append({
            "tag": "byeDPI",
            "protocol": "socks",
            "settings": {"servers": [{"address": "127.0.0.1", "port": 12800, "users": []}]},
        })
    if args.add_warp:
        to_add.append({
            "tag": "warp-awg-fast",
            "protocol": "socks",
            "settings": {"servers": [{"address": "127.0.0.1", "port": 12802, "users": []}]},
        })
    if args.add_opera_eu:
        to_add.append({
            "tag": "opera-eu",
            "protocol": "http",
            "settings": {"servers": [{"address": "127.0.0.1", "port": 18080}]},
        })
    if args.add_opera_am:
        to_add.append({
            "tag": "opera-am",
            "protocol": "http",
            "settings": {"servers": [{"address": "127.0.0.1", "port": 18081}]},
        })

    if to_add or args.add_udp_rules:
        cur.execute("SELECT value FROM settings WHERE key = 'xrayTemplateConfig'")
        row = cur.fetchone()
        if not row:
            print("ERROR: xrayTemplateConfig not found in settings table!", file=sys.stderr)
            conn.close()
            sys.exit(1)
        tpl = json.loads(row[0])
        if to_add:
            outbounds = tpl.get("outbounds", [])
            existing_tags = {o.get("tag") for o in outbounds}
            added_tags = []
            for ob in to_add:
                if ob["tag"] not in existing_tags:
                    outbounds.append(ob)
                    existing_tags.add(ob["tag"])
                    added_tags.append(ob["tag"])
            tpl["outbounds"] = outbounds
            print(f"[xui] Added outbounds: {added_tags if added_tags else 'none (already present)'}")

        if args.add_udp_rules:
            rules = tpl.get("routing", {}).get("rules", [])
            has_dns53 = any(r.get("port") == "53" and r.get("outboundTag") == "direct" for r in rules)
            has_quic = any(r.get("network") == "udp" and r.get("port") == "443" and r.get("outboundTag") == "blocked" for r in rules)
            has_udp_fallback = any(r.get("network") == "udp" and not r.get("port") and r.get("outboundTag") == "direct" for r in rules)

            if not has_dns53:
                idx = 1 if (rules and rules[0].get("outboundTag") == "api") else 0
                rules.insert(idx, {
                    "type": "field",
                    "enabled": True,
                    "network": "tcp,udp",
                    "port": "53",
                    "outboundTag": "direct",
                })
            if not has_quic:
                rules.append({
                    "type": "field",
                    "enabled": True,
                    "network": "udp",
                    "port": "443",
                    "outboundTag": "blocked",
                })
            if not has_udp_fallback:
                rules.append({
                    "type": "field",
                    "enabled": True,
                    "network": "udp",
                    "outboundTag": "direct",
                })
            tpl.setdefault("routing", {})["rules"] = rules
            print("[xui] Ensured DNS (53->direct), QUIC (udp/443->blocked), and fallback UDP (udp->direct) rules.")

        cur.execute(
            "UPDATE settings SET value = ? WHERE key = 'xrayTemplateConfig'",
            (json.dumps(tpl, ensure_ascii=False, indent=2),),
        )

    conn.commit()
    conn.close()


if __name__ == "__main__":
    main()
