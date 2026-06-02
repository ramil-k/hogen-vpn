#!/usr/bin/env bash
# watchdog.sh — protocol health check + auto-remediation
#
# Runs every 5 min via /etc/cron.d/hogen-watchdog (installed by setup-watchdog.sh).
# Tests each protocol endpoint from the server and restarts failed containers.
# Sends Telegram notifications on state changes (requires TG_BOT_TOKEN + TG_CHAT_ID in .env).
#
# Self-healing actions:
#   container down → docker compose restart <service>
#   Hysteria2 unreachable → restart container (likely config issue or OOM)
#   All protocols down → alert (IP may be blocked; human action required)
#   CF tunnel down → restart cloudflared container
#
# Note: This script probes from the server itself — it cannot detect whether clients
# can reach the server from inside Russia. For external probing, set up a probe agent
# (see docs/relay-vps-setup.md §External probe agent).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"
LOG_TAG="hogen-watchdog"
COMPOSE="${SCRIPT_DIR}/docker-compose.yml"
STATE_FILE="/run/hogen-watchdog.state"

[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"
source "${SCRIPT_DIR}/lib/notify.sh"

_log()  { logger -t "$LOG_TAG" "$*"; }
_ok()   { _log "[OK]   $*"; }
_warn() { _log "[WARN] $*"; }
_err()  { _log "[ERR]  $*"; }

# ── helpers ───────────────────────────────────────────────────────────────────

# TCP connect check (1s timeout)
_tcp_ok() {
  local host="$1" port="$2"
  timeout 1 bash -c "echo >/dev/tcp/${host}/${port}" 2>/dev/null
}

# Docker container running?
_ctr_ok() {
  docker compose -f "$COMPOSE" ps --services --status running 2>/dev/null | grep -qx "$1"
}

# Restart a docker service, notify if it was down
_restart() {
  local svc="$1" reason="$2"
  _warn "Restarting ${svc}: ${reason}"
  docker compose -f "$COMPOSE" restart "$svc" 2>/dev/null || true
  notify_send "🔄 <b>${svc}</b> restarted on <code>${VPN_DNS_NAME:-${SERVER_IP:-host}}</code>\nReason: ${reason}"
}

# ── state tracking (suppress repeat alerts) ──────────────────────────────────

declare -A PREV_STATE=()
_load_state() {
  [[ -f "$STATE_FILE" ]] && while IFS='=' read -r k v; do PREV_STATE["$k"]="$v"; done < "$STATE_FILE" || true
}
_save_state() {
  : > "$STATE_FILE"
  for k in "${!PREV_STATE[@]}"; do printf '%s=%s\n' "$k" "${PREV_STATE[$k]}" >> "$STATE_FILE"; done
}
_state_changed() {
  local key="$1" cur="$2"
  [[ "${PREV_STATE[$key]:-}" != "$cur" ]]
}
_update_state() {
  PREV_STATE["$1"]="$2"
}

_load_state

# ── checks ────────────────────────────────────────────────────────────────────

FAILURES=0
ALL_CHECKS=0

_check() {
  local name="$1" ok="$2"        # ok=0 means pass, 1 means fail
  (( ALL_CHECKS++ ))
  if [[ "$ok" -eq 0 ]]; then
    _ok "${name}"
    if _state_changed "$name" "ok"; then
      notify_send "✅ <b>${name}</b> recovered on <code>${VPN_DNS_NAME:-${SERVER_IP:-host}}</code>"
      _update_state "$name" "ok"
    fi
  else
    (( FAILURES++ ))
    _err "${name} FAILED"
    if _state_changed "$name" "fail"; then
      notify_send "⚠️ <b>${name}</b> DOWN on <code>${VPN_DNS_NAME:-${SERVER_IP:-host}}</code>"
      _update_state "$name" "fail"
    fi
  fi
}

# ── check each protocol ───────────────────────────────────────────────────────

# 1. MTProxy: container health + TCP
if _ctr_ok "mtg" || _ctr_ok "telemt"; then
  MTG_PORT="${MTG_PORT:-2083}"
  _tcp_ok "127.0.0.1" "$MTG_PORT" && _check "MTProxy" 0 || {
    _check "MTProxy" 1
    _ctr_ok "mtg"    && _restart "mtg"    "TCP ${MTG_PORT} unreachable"
    _ctr_ok "telemt" && _restart "telemt" "TCP ${MTG_PORT} unreachable"
  }
fi

# 2. Xray VLESS+Reality: container health + TCP 8443
if _ctr_ok "xray"; then
  _tcp_ok "127.0.0.1" "8443" && _check "Xray/REALITY" 0 || {
    _check "Xray/REALITY" 1
    _restart "xray" "TCP 8443 unreachable"
    # Also rotate cover domain immediately on failure
    if [[ -x "${SCRIPT_DIR}/rotate-reality-cover.sh" ]]; then
      _warn "Rotating cover domain after Xray failure"
      bash "${SCRIPT_DIR}/rotate-reality-cover.sh" --once 2>/dev/null || true
    fi
  }
else
  _check "Xray/REALITY" 1
fi

# 3. Hysteria2: container health (UDP hard to test locally without client)
if docker compose -f "$COMPOSE" config --services 2>/dev/null | grep -qx "hysteria2"; then
  _ctr_ok "hysteria2" && _check "Hysteria2" 0 || {
    _check "Hysteria2" 1
    _restart "hysteria2" "container not running"
  }
fi

# 4. Cloudflare tunnel: container health + xray WS port 8080
if docker compose -f "$COMPOSE" config --services 2>/dev/null | grep -qx "cloudflared"; then
  _ctr_ok "cloudflared" && _tcp_ok "127.0.0.1" "8080" && _check "CF-tunnel/WS" 0 || {
    _check "CF-tunnel/WS" 1
    _ctr_ok "cloudflared" || _restart "cloudflared" "container not running"
    _ctr_ok "xray" && ! _tcp_ok "127.0.0.1" "8080" && _restart "xray" "WS port 8080 unreachable"
  }
fi

# ── all-down alert ────────────────────────────────────────────────────────────

if [[ "$FAILURES" -ge "$ALL_CHECKS" && "$ALL_CHECKS" -gt 0 ]]; then
  if _state_changed "all-down" "true"; then
    notify_send "🔴 <b>ALL PROTOCOLS DOWN</b> on <code>${VPN_DNS_NAME:-${SERVER_IP:-host}}</code>
IP may be range-blocked. Check:
1. <code>docker compose ps</code>
2. <code>curl -v https://${VPN_DNS_NAME:-&lt;VPN_DNS_NAME&gt;}</code>
3. Consider relay VPS or IP rotation."
    _update_state "all-down" "true"
  fi
else
  _update_state "all-down" "false"
fi

_save_state
