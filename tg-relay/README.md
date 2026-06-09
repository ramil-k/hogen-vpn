# tg-relay — Telegram egress relay

A small Shadowsocks-2022 relay for networks that **filter Telegram**. An upstream proxy
edge (in the filtered network) routes only Telegram traffic to this relay, which runs on
a host that *can* reach Telegram and egresses it there. Everything else exits at the edge.

```
client → edge proxy ─┬─ Telegram (geoip:telegram + CIDRs + geosite:telegram) → SS → tg-relay → Telegram
                     └─ everything else                                        → edge's direct exit
```

Placeholders below — substitute your own:
- `<RELAY_HOST>` — host running this relay (must reach Telegram).
- `<EDGE_HOST>` — the upstream proxy edge that routes Telegram here.

## Why Shadowsocks-2022
Simple, encrypted, needs no cert/cover for a server-to-server hop that is firewalled to a
single source. `2022-blake3-aes-128-gcm` carries **both TCP and UDP** — UDP is required
for Telegram voice/video calls (allow `8443/udp` too).

## Setup (on `<RELAY_HOST>`)

```bash
mkdir -p /opt/tg-proxy && cd /opt/tg-proxy
cp <repo>/tg-relay/config.json.example config.json
KEY=$(openssl rand -base64 16)
sed -i "s|REPLACE_ME__.*|${KEY}|" config.json     # key must match the edge's tg-out password
cp <repo>/tg-relay/docker-compose.yml .

# firewall: reachable ONLY from the edge, TCP and UDP (ufw needs an address)
EDGE_IP=$(getent hosts <EDGE_HOST> | awk '{print $1}' | head -1)
ufw allow from "$EDGE_IP" to any port 8443 proto tcp
ufw allow from "$EDGE_IP" to any port 8443 proto udp   # UDP = Telegram calls

docker compose up -d                               # restart: unless-stopped → survives reboot
echo "SS key (use as the edge tg-out password): ${KEY}"
```

## Edge side (the routing)
On `<EDGE_HOST>`, add a `shadowsocks` outbound `tg-out` → `<RELAY_HOST>:8443` (same
key/method) and routing rules sending `geosite:telegram` + `geoip:telegram` + the
Telegram CIDRs to `tg-out`; everything else stays on the edge's direct outbound.

## Optional hardening — keep the relay from reaching your own infra
If you want the relay to *only* ever reach Telegram (never loop back to your own hosts),
add a routing block (replace `<your-infra-domain>` with your domain):

```json
"outbounds": [
  { "protocol": "freedom",  "tag": "direct" },
  { "protocol": "blackhole","tag": "block"  }
],
"routing": {
  "domainStrategy": "AsIs",
  "rules": [
    { "type": "field", "outboundTag": "block", "domain": ["domain:<your-infra-domain>"] },
    { "type": "field", "outboundTag": "block", "ip": ["geoip:private"] }
  ]
}
```

## Notes
- `config.json` (holds the SS key) is **gitignored** — never commit it. The key lives only
  on the relay host + in the edge's `tg-out` outbound.
- The relay is single-source-locked; if the edge's IP changes, update both ufw rules.
- Pair with an auto-restart hook (`restart: unless-stopped` + a `@reboot` container start)
  so the relay survives reboots.
