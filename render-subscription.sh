#!/usr/bin/env bash
# render-subscription.sh — generate sing-box subscription JSON
#
# Writes $WEBROOT/sub/$SUB_TOKEN/singbox.json with a sing-box config containing:
#   - All active protocol outbounds (VLESS+Reality, Hysteria2, VLESS+WS+CF, MTProxy-TLS)
#   - urltest outbound: auto-selects fastest working protocol every 3 min
#   - selector outbound: manual override via Clash API
#
# Usage: render-subscription.sh [WEBROOT]
# WEBROOT defaults to /var/www/vpn (same as setup-nginx.sh CREDENTIALS_WEBROOT)
#
# Called by:
#   - setup-nginx.sh (initial render)
#   - rotate-reality-cover.sh (re-render on cover domain rotation)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"

source "${SCRIPT_DIR}/lib/log.sh"
[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"

WEBROOT="${1:-${CREDENTIALS_WEBROOT:-/var/www/vpn}}"

# Guard: SUB_TOKEN required
[[ -n "${SUB_TOKEN:-}" ]] || {
  log_warn "SUB_TOKEN not set — skipping subscription render. Run generate-secrets.sh first."
  exit 0
}

SUB_DIR="${WEBROOT}/sub/${SUB_TOKEN}"
SUB_FILE="${SUB_DIR}/singbox.json"
mkdir -p "$SUB_DIR"

VPN_HOST="${VPN_DNS_NAME:-${SERVER_IP:-}}"
[[ -n "$VPN_HOST" ]] || { log_error "VPN_DNS_NAME or SERVER_IP must be set"; exit 1; }

# ── build sing-box JSON via python3 ──────────────────────────────────────────
# Avoids bash heredoc escaping hell for nested JSON.

python3 - <<PYEOF
import json, os, sys

host          = os.environ.get('VPN_DNS_NAME') or os.environ.get('SERVER_IP', '')
creds_domain  = os.environ.get('CREDENTIALS_DOMAIN', host)
xray_uuid     = os.environ.get('XRAY_UUID', '')
xray_pub_key  = os.environ.get('XRAY_PUBLIC_KEY', '')
xray_short_id = os.environ.get('XRAY_SHORT_ID', '')
xray_sni      = os.environ.get('XRAY_SNI', '')
h2_password   = os.environ.get('HYSTERIA2_PASSWORD', '')
h2_hop_ports  = os.environ.get('HYSTERIA2_HOP_PORTS', '20000-50000')
h2_hop_start  = int(h2_hop_ports.split('-')[0])
h2_hop_end    = int(h2_hop_ports.split('-')[1])
vless_ws_uri  = os.environ.get('VLESS_WS_URI', '')
cf_hostname   = os.environ.get('CF_TUNNEL_HOSTNAME', '')

outbounds   = []
tags        = []

# ── VLESS+Reality ─────────────────────────────────────────────────────────────
if xray_uuid and xray_pub_key and xray_sni:
    tags.append('vless-reality')
    outbounds.append({
        'type': 'vless',
        'tag':  'vless-reality',
        'server': host,
        'server_port': 443,
        'uuid': xray_uuid,
        'flow': 'xtls-rprx-vision',
        'tls': {
            'enabled': True,
            'server_name': xray_sni,
            'utls': {'enabled': True, 'fingerprint': 'chrome'},
            'reality': {
                'enabled': True,
                'public_key': xray_pub_key,
                'short_id': xray_short_id,
            },
        },
    })

# ── Hysteria2 direct ──────────────────────────────────────────────────────────
if h2_password:
    tags.append('hysteria2')
    outbounds.append({
        'type': 'hysteria2',
        'tag':  'hysteria2',
        'server': host,
        'server_port': 443,
        'password': h2_password,
        'tls': {
            'enabled': True,
            'server_name': creds_domain,
        },
    })

# ── Hysteria2 port hopping ────────────────────────────────────────────────────
if h2_password:
    tags.append('hysteria2-hop')
    outbounds.append({
        'type': 'hysteria2',
        'tag':  'hysteria2-hop',
        'server': host,
        'server_port': h2_hop_start,
        'hop_ports': f'{h2_hop_start}-{h2_hop_end}',
        'hop_interval': '30s',
        'password': h2_password,
        'tls': {
            'enabled': True,
            'server_name': creds_domain,
        },
    })

# ── VLESS+WS+CF CDN ───────────────────────────────────────────────────────────
if vless_ws_uri and cf_hostname and xray_uuid:
    tags.append('vless-ws-cf')
    outbounds.append({
        'type': 'vless',
        'tag':  'vless-ws-cf',
        'server': cf_hostname,
        'server_port': 443,
        'uuid': xray_uuid,
        'flow': '',
        'transport': {
            'type': 'ws',
            'path': '/vless-ws',
            'headers': {'Host': cf_hostname},
        },
        'tls': {
            'enabled': True,
            'server_name': cf_hostname,
        },
    })

# ── urltest — auto-selects fastest ───────────────────────────────────────────
if tags:
    outbounds.append({
        'type':      'urltest',
        'tag':       'auto',
        'outbounds': tags[:],
        'url':       'https://www.gstatic.com/generate_204',
        'interval':  '3m',
        'tolerance': 50,
        'idle_timeout': '30m',
        'interrupt_exist_connections': False,
    })

# ── selector — manual override ────────────────────────────────────────────────
if tags:
    outbounds.append({
        'type':      'selector',
        'tag':       'select',
        'outbounds': ['auto'] + tags,
        'default':   'auto',
    })

outbounds += [
    {'type': 'direct', 'tag': 'direct'},
    {'type': 'block',  'tag': 'block'},
    {'type': 'dns',    'tag': 'dns-out'},
]

config = {
    'log':  {'level': 'warn', 'timestamp': True},
    'dns': {
        'servers': [
            {'tag': 'google',   'address': 'tls://8.8.8.8'},
            {'tag': 'local',    'address': '223.5.5.5', 'detour': 'direct'},
        ],
        'rules': [
            {'outbound': 'any',    'server': 'local'},
            {'rule_set': 'geoip-cn', 'server': 'local'},
        ],
        'final': 'google',
        'independent_cache': True,
    },
    'inbounds': [
        {
            'type': 'tun',
            'tag':  'tun-in',
            'inet4_address': '172.19.0.1/30',
            'inet6_address': 'fdfe:dcba:9876::1/126',
            'auto_route': True,
            'strict_route': True,
            'sniff': True,
            'sniff_override_destination': True,
        },
        {
            'type': 'mixed',
            'tag':  'mixed-in',
            'listen': '127.0.0.1',
            'listen_port': 2080,
            'sniff': True,
        },
    ],
    'outbounds': outbounds,
    'route': {
        'rules': [
            {'protocol': 'dns',      'outbound': 'dns-out'},
            {'rule_set': 'geoip-cn', 'outbound': 'direct'},
            {'rule_set': 'geosite-cn', 'outbound': 'direct'},
        ],
        'rule_set': [
            {
                'tag': 'geoip-cn',
                'type': 'remote',
                'format': 'binary',
                'url': 'https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs',
                'download_detour': 'select',
            },
            {
                'tag': 'geosite-cn',
                'type': 'remote',
                'format': 'binary',
                'url': 'https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs',
                'download_detour': 'select',
            },
        ],
        'final': 'select',
        'auto_detect_interface': True,
    },
    'experimental': {
        'clash_api': {
            'external_controller': '127.0.0.1:9090',
            'external_ui': 'dashboard',
            'secret': '',
        },
        'cache_file': {'enabled': True},
    },
}

print(json.dumps(config, ensure_ascii=False, indent=2))
PYEOF

log_ok "Subscription written: ${SUB_FILE}"

# Write SUB_URL to .env
SUB_URL="https://${CREDENTIALS_DOMAIN:-${VPN_HOST}}/${PAGE_TOKEN:-sub}/sub/${SUB_TOKEN}/singbox.json"

# env_write helper (inline if lib/env.sh not sourced)
_env_write() {
  local key="$1" val="$2"
  if [[ -f "$ENV_FILE" ]]; then
    if grep -q "^${key}=" "$ENV_FILE"; then
      sed -i "s|^${key}=.*|${key}=${val}|" "$ENV_FILE"
    else
      printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
    fi
  fi
}

_env_write "SUB_URL" "$SUB_URL"
log_info "  SUB_URL = ${SUB_URL}"
