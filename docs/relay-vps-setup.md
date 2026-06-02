# Relay VPS Setup (Cheap Russian Relay)

A domestic Russian VPS with a non-blocked IP acts as a transparent relay to your main VPS.
TSPU sees Russian-client → Russian-IP (allowed) and cannot inspect beyond that.

---

## Architecture

```
[Russian client]
       │
       ▼ TCP/UDP 443 (or 2083)
[Relay VPS — Russian IP]   ← Aeza.net RU, Timeweb, etc. ~$3/mo
    realm relay             ← stateless, no keys stored here
       │
       ▼ TCP/UDP 443 (same port)
[Main VPS — DigitalOcean AMS3/FRA1]
    nginx + xray + hysteria2 + ...
```

The relay does **not** decrypt anything. It is purely a TCP/UDP forwarder.

---

## Provider Selection

| Provider | Price | Location | Notes |
|---|---|---|---|
| [Aeza.net](https://aeza.net/) | ~€2-4/mo | RU (Moscow, SPb) | Accepts crypto; good for this purpose |
| [Timeweb Cloud](https://timeweb.cloud/) | ~$3/mo | RU | Popular, stable IPs |
| [Selectel](https://selectel.ru/) | ~$5/mo | RU | Enterprise-grade |
| [VDSina](https://vdsina.ru/) | ~$4/mo | RU | Affordable VPS |

**Requirements for relay VPS:**
- Ubuntu 22.04 or Debian 12
- 1 vCPU, 512MB RAM minimum (realm uses <1% CPU at 1Gbps)
- Port 443 TCP+UDP open (not filtered by provider)
- Port 2083 TCP open (MTProxy)

---

## Quick Setup

On the relay VPS (as root):

```bash
# Install realm relay
MAIN_VPS_IP=<your-main-vps-ip> bash /tmp/setup-relay.sh
```

Or to pass the hop range explicitly:
```bash
MAIN_VPS_IP=<main-ip> HOP_PORTS=20000-50000 bash /tmp/setup-relay.sh
```

**Copy the script to the relay VPS:**
```bash
# From main VPS
scp /opt/hogen-vpn/setup-relay.sh root@<relay-ip>:/tmp/
ssh root@<relay-ip> "MAIN_VPS_IP=$(curl -s https://api.ipify.org) bash /tmp/setup-relay.sh"
```

---

## What the Script Installs

1. **realm** binary (`/usr/local/bin/realm`) — Rust-based TCP/UDP relay, stateless, zero config state
2. **`/etc/realm.toml`** — forwards:
   - TCP 443 → main VPS TCP 443 (VLESS+Reality, VLESS+WS, nginx)
   - TCP 2083 → main VPS TCP 2083 (MTProxy)
   - UDP 443 → main VPS UDP 443 (Hysteria2 direct)
3. **iptables DNAT** — UDP 20000-50000 → main VPS UDP 443 (Hysteria2 port hopping)
4. **systemd service** — `realm.service`, enabled and started
5. **sysctl** — `net.ipv4.ip_forward=1`

---

## Update Main VPS After Relay Setup

After `setup-relay.sh` completes, add the relay host to main VPS `.env`:

```bash
# On main VPS
echo "RELAY_HOST=<relay-ip-or-domain>" >> /opt/hogen-vpn/.env

# Regenerate subscription and credentials page
cd /opt/hogen-vpn
bash render-subscription.sh
bash render-credentials-page.sh
```

The subscription JSON (`/sub/`) will now include relay-based URIs alongside direct URIs.
Clients using sing-box subscription will automatically try both and use the fastest.

---

## Manual realm Management

```bash
# Check status
systemctl status realm

# View logs
journalctl -u realm -f

# Restart after config change
systemctl restart realm

# Test TCP forward
nc -zv <relay-ip> 443

# Test UDP (sends one UDP packet)
echo -n '' | nc -u -w1 <relay-ip> 443
```

---

## DNS Setup (Optional but Recommended)

Instead of using the relay IP directly, add a subdomain pointing to the relay:

1. In Cloudflare DNS (unproxied — orange cloud OFF):
   ```
   relay.yourdomain.com  A  <relay-ip>  (DNS only, no proxy)
   ```
2. Update `.env`:
   ```
   RELAY_HOST=relay.yourdomain.com
   ```

Using a domain instead of an IP lets you switch relays without reconfiguring clients
(just update the DNS record).

---

## External Probe Agent (Optional)

For true self-healing, the relay VPS can also run a probe agent that tests main VPS
connectivity and reports back:

```bash
# On relay VPS — install simple probe cron
cat > /etc/cron.d/hogen-probe <<'CRON'
*/5 * * * * root curl -sf --max-time 5 https://<main-vps-domain>/<PAGE_TOKEN>/status \
  | grep -q '"ok":true' || curl -sf \
  "https://api.telegram.org/bot<TG_BOT_TOKEN>/sendMessage?chat_id=<TG_CHAT_ID>&text=PROBE+FAIL"
CRON
```

This is a minimal probe — it will alert if the credentials page is unreachable from the relay IP.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `realm` exits on start | Bad TOML config | `realm --check /etc/realm.toml` |
| TCP 443 not forwarding | Provider blocks port 443 outbound | Contact provider or use port 2083 |
| UDP not forwarding | Missing `use_udp = true` in realm.toml or no MASQUERADE rule | Check `/etc/realm.toml` and `iptables -t nat -L` |
| Hop range (20000-50000) not working | Missing DNAT rule | Re-run `setup-relay.sh` or add rule manually |
| High latency | Long relay path (e.g., RU→NL→AMS3) | Choose DO FRA1 as main VPS for lower latency |

---

## Replacing a Blocked Relay

When the relay VPS IP is blocked:

1. Provision a new relay VPS with a fresh IP
2. Copy and run `setup-relay.sh` on it
3. Update `.env` on main VPS: `RELAY_HOST=<new-relay-ip>`
4. Run `render-subscription.sh` and `render-credentials-page.sh`
5. Clients using the sing-box subscription auto-update within minutes

Because `realm` is stateless (no keys, no session state), setting up a new relay takes
under 5 minutes.

---

## Costs Summary

| Item | Cost |
|---|---|
| Relay VPS (Aeza.net RU, 1 vCPU 512MB) | ~€2-3/month |
| Main VPS (DO AMS3, 1 vCPU 1GB) | ~$6/month |
| Domain (Cloudflare) | ~$10/year |
| Cloudflare tunnel | Free |
| **Total** | **~$9-10/month** |
