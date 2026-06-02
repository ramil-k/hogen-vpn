# Cloudflare Zero Trust Tunnel Setup

This guide sets up a Cloudflare Tunnel to front your VLESS+WebSocket endpoint.
The tunnel provides a CDN-backed IP (Cloudflare) instead of your VPS IP —
useful when the VPS IP is range-blocked but Cloudflare IPs remain accessible.

---

## What This Does

```
Client → Cloudflare edge (CDN IP) → Tunnel → hogen-vpn xray container :8080
```

- Client connects to `vpn.yourdomain.com` (a Cloudflare-proxied DNS record)
- Cloudflare terminates TLS, forwards to the `cloudflared` container via the tunnel
- `cloudflared` forwards to `http://xray:8080` (VLESS+WS inbound, no TLS — CF handles it)
- Your VPS IP is never exposed in DNS; Cloudflare acts as IP shield

---

## Prerequisites

- A domain on Cloudflare (free plan works)
- hogen-vpn Phase 2 deployed (the `xray` container with WS inbound on `:8080`)
- Root access to the VPS

---

## Step 1 — Create the Tunnel

1. Go to [Cloudflare Zero Trust](https://one.dash.cloudflare.com/)
2. Left sidebar → **Networks** → **Tunnels**
3. Click **Create a tunnel**
4. Choose **Cloudflared** → **Next**
5. Give the tunnel a name (e.g., `hogen-vpn`) → **Save tunnel**
6. On the **Install connector** page, select **Docker**
7. Copy the `--token` value from the `docker run` command shown — it is a long base64 JWT

The token looks like:
```
eyJhIjoiMWE...long...string...
```

---

## Step 2 — Configure Public Hostname

While still in the tunnel configuration:

1. Click **Next** past the connector step
2. Click **Add a public hostname**
3. Fill in:
   | Field | Value |
   |---|---|
   | Subdomain | `vpn` (or any name you choose) |
   | Domain | your Cloudflare domain |
   | Type | `HTTP` |
   | URL | `xray:8080` |
4. Click **Save hostname**

The public hostname will be `vpn.yourdomain.com`.

> **Important:** The service type is `HTTP` (not HTTPS), because `cloudflared`
> connects to the xray container over the Docker internal network. TLS is
> terminated at the Cloudflare edge — the tunnel itself is already encrypted.

---

## Step 3 — Enable TLS Encryption in CF Settings

In **Cloudflare Dashboard** (the regular DNS dashboard, not Zero Trust):

1. Select your domain
2. **SSL/TLS** → **Overview** → set to **Full** (not Full Strict, since the origin is HTTP)
3. **SSL/TLS** → **Edge Certificates** → enable **Always Use HTTPS**

---

## Step 4 — Deploy on the VPS

```bash
cd /opt/hogen-vpn

# Write token and hostname to .env
cat >> .env <<EOF
CF_TUNNEL_TOKEN=eyJhIjoiMWE...your-token...
CF_TUNNEL_HOSTNAME=vpn.yourdomain.com
EOF

# Run setup script — validates token, writes VLESS_WS_URI to .env
bash setup-cftunnel.sh

# Start the cloudflared container
docker compose --profile cftunnel up -d cloudflared
```

Check status:
```bash
docker compose logs -f cloudflared
```

You should see:
```
cloudflared[1] INF Connection established connIndex=0 location=AMS
```

---

## Step 5 — Test the Tunnel

```bash
# Test that xray WS port is reachable through the tunnel
curl -sI --http1.1 -H "Host: vpn.yourdomain.com" \
  "https://vpn.yourdomain.com/vless-ws" | head -5
```

A `101 Switching Protocols` or `400 Bad Request` response (not a connection refused)
means the tunnel is working. WS upgrade requires a proper VLESS client, so 400 is expected.

---

## Step 6 — Import Client URI

The VLESS_WS_URI is written to `.env` by `setup-cftunnel.sh` and rendered on the
credentials page automatically. It looks like:

```
vless://UUID@vpn.yourdomain.com:443?encryption=none&security=tls&sni=vpn.yourdomain.com&type=ws&path=%2Fvless-ws#VLESS-WS-CF
```

Import into:
- **Hiddify** — Paste URI in "Add profile from clipboard"
- **NekoBox** — Add → Import from clipboard
- **sing-box** — via the subscription endpoint (automatic after sing-box subscription is configured)

---

## Costs

| Resource | Cost |
|---|---|
| Cloudflare tunnel | Free |
| Cloudflare Zero Trust (up to 50 users) | Free |
| Domain on Cloudflare | ~$10/year (or free with `.cf`/`.tk` at Freenom) |

The tunnel runs as a Docker container on your existing VPS — no additional server needed.

---

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `cloudflared` exits immediately | Invalid token | Copy token again from CF dashboard |
| `Connection refused` from client | xray port 8080 not exposed | Check `docker compose ps`; xray must expose 8080 |
| `502 Bad Gateway` | cloudflared can't reach xray | Check xray is on same Docker network (`hogen-net`) |
| CF blocks tunnel (ToS) | Proxy traffic detected | Use for backup only; don't exceed ~1TB/mo |
| DNS shows real VPS IP | DNS record not proxied | Ensure the hostname DNS record has orange cloud (proxied) |

---

## Security Notes

- **Cloudflare can see your traffic** in transit (they terminate TLS at the edge).
  This is unavoidable when using CF as a CDN. Payload remains encrypted by VLESS.
- **Do not proxy `*.vless-reality.*` through Cloudflare** — XTLS-Vision breaks with HTTP proxy.
  Only VLESS+WS (flow="") works through CF.
- **Use as backup only.** Cloudflare ToS prohibits using their service as a proxy.
  Using this as the primary protocol risks tunnel termination. Keep VLESS+Reality as primary.
