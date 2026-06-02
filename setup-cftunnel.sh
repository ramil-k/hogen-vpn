#!/usr/bin/env bash
set -euo pipefail

# setup-cftunnel.sh — Configure Cloudflare Zero Trust tunnel for VLESS+WS CDN path.
#
# Prerequisites (one-time, done in the Cloudflare dashboard):
#   1. Log in to https://one.dash.cloudflare.com/
#   2. Go to Networks → Tunnels → Create a tunnel (Cloudflared type)
#   3. Name the tunnel (e.g. "hogen-vpn")
#   4. Add a Public Hostname ingress rule:
#        Subdomain: <choose>   Domain: <your CF zone>   Service: HTTP  http://xray:8080
#   5. Copy the tunnel token shown on the "Install connector" step
#   6. Note the full public hostname (e.g. vpn.example.com or <uuid>.cfargotunnel.com)
#
# This script reads CF_TUNNEL_TOKEN and CF_TUNNEL_HOSTNAME from the environment
# (or .env), validates them, writes VLESS_WS_URI, and prints connection instructions.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/log.sh
source "${SCRIPT_DIR}/lib/log.sh"
# shellcheck source=lib/env.sh
source "${SCRIPT_DIR}/lib/env.sh"

ENV_FILE="${SCRIPT_DIR}/.env"
FORCE=false
DRY_RUN=false

for arg in "$@"; do
  case "$arg" in
    --force)   FORCE=true ;;
    --dry-run) DRY_RUN=true ;;
  esac
done

# ── Load .env ──────────────────────────────────────────────────────────────────
[[ -f "$ENV_FILE" ]] || { log_error ".env not found — run generate-secrets.sh first"; exit 1; }
set -a; source "$ENV_FILE"; set +a

[[ -n "${XRAY_UUID:-}" ]] || { log_error "XRAY_UUID missing — run setup-xray.sh first"; exit 1; }

# ── Check if already configured ───────────────────────────────────────────────
if [[ -n "${CF_TUNNEL_TOKEN:-}" && -n "${CF_TUNNEL_HOSTNAME:-}" && "$FORCE" == "false" ]]; then
  log_info "CF tunnel already configured (hostname: ${CF_TUNNEL_HOSTNAME}). Pass --force to reconfigure."
  exit 0
fi

# ── Collect CF_TUNNEL_TOKEN ───────────────────────────────────────────────────
if [[ -z "${CF_TUNNEL_TOKEN:-}" ]]; then
  log_error "CF_TUNNEL_TOKEN is not set."
  log_info  "Steps to obtain a token:"
  log_info  "  1. https://one.dash.cloudflare.com/ → Networks → Tunnels → Create tunnel"
  log_info  "  2. Choose 'Cloudflared' type, name it 'hogen-vpn'"
  log_info  "  3. Add a Public Hostname: Service type HTTP, URL http://xray:8080"
  log_info  "  4. Copy the token from the 'Install connector' step"
  log_info  "  5. Export CF_TUNNEL_TOKEN=<token> then re-run this script"
  log_info  "     OR add CF_TUNNEL_TOKEN=<token> to .env manually"
  exit 1
fi

if [[ -z "${CF_TUNNEL_HOSTNAME:-}" ]]; then
  log_error "CF_TUNNEL_HOSTNAME is not set."
  log_info  "Set CF_TUNNEL_HOSTNAME to the public hostname configured in the CF tunnel ingress rule."
  log_info  "Example: CF_TUNNEL_HOSTNAME=vpn.example.com"
  exit 1
fi

# ── Validate token looks plausible (base64-encoded JSON, starts with ey or is long) ──
if [[ ${#CF_TUNNEL_TOKEN} -lt 50 ]]; then
  log_error "CF_TUNNEL_TOKEN looks too short — expected a long base64 JWT from the CF dashboard"
  exit 1
fi

# ── Build VLESS WS URI ─────────────────────────────────────────────────────────
VLESS_WS_URI="vless://${XRAY_UUID}@${CF_TUNNEL_HOSTNAME}:443?type=ws&path=/vpn&security=tls&sni=${CF_TUNNEL_HOSTNAME}&fp=chrome&alpn=h2%2Chttp%2F1.1#VPN-WS-CF"

log_info "Cloudflare tunnel: ${CF_TUNNEL_HOSTNAME} → xray:8080/vpn"
log_info "VLESS WS URI: ${VLESS_WS_URI}"

if [[ "$DRY_RUN" == "true" ]]; then
  log_info "[dry-run] Would write CF_TUNNEL_TOKEN, CF_TUNNEL_HOSTNAME, VLESS_WS_URI to .env"
  exit 0
fi

# ── Persist to .env ────────────────────────────────────────────────────────────
env_write CF_TUNNEL_TOKEN    "$CF_TUNNEL_TOKEN"
env_write CF_TUNNEL_HOSTNAME "$CF_TUNNEL_HOSTNAME"
env_write VLESS_WS_URI       "$VLESS_WS_URI"

log_ok "CF tunnel config written to .env"
log_info "Enable the tunnel: docker compose --profile cftunnel up -d cloudflared"
log_info "Client app: Hiddify or NekoBox (Android), sing-box (iOS) — paste the VLESS WS URI"
