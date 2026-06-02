#!/usr/bin/env bash
# lib/network-mode.sh — server-side outbound connectivity classifier.
#
# Exports detect_network_mode() which probes whether:
#   normal    — arbitrary foreign HTTPS is reachable (no active whitelist blocking)
#   dpi       — domestic HTTPS works but foreign IPs are slow/unreliable
#   whitelist — only domestic/CDN IPs are reachable; arbitrary foreign IPs fail
#   unknown   — cannot determine (curl not available, timeout, etc.)
#
# This does NOT reflect what Russian *clients* can reach — it reflects the
# server's outbound perspective to help decide which cover domain tier to use.
# Operators can override the result by setting COVER_DOMAIN_TIER in .env.
#
# Usage:
#   source "${SCRIPT_DIR}/lib/network-mode.sh"
#   mode=$(detect_network_mode)   # writes to stdout; exits 0 always
#   echo "$mode"                  # one of: normal dpi whitelist unknown

# Timeout (seconds) per probe.
_NM_TIMEOUT="${NETWORK_MODE_PROBE_TIMEOUT:-4}"

# Returns 0 if HTTPS to the given host responds within timeout; 1 otherwise.
_nm_probe() {
  local host="$1"
  curl --silent --max-time "$_NM_TIMEOUT" --head "https://${host}/" \
       -o /dev/null 2>/dev/null
}

detect_network_mode() {
  # Require curl.
  command -v curl &>/dev/null || { echo "unknown"; return 0; }

  # ── Tier 1: neutral foreign IPs unlikely to be blocked under normal DPI ────
  # Cloudflare (1.1.1.1) and Google (8.8.8.8) — blocked in full whitelist mode.
  local _foreign_ok=false
  if _nm_probe "1.1.1.1" || _nm_probe "www.google.com"; then
    _foreign_ok=true
  fi

  # ── Tier 2: major CDN / infrastructure whitelisted in most RU ISPs ─────────
  # Akamai CDN fronts Russian banking sites; Fastly fronts various .ru content.
  local _cdn_ok=false
  if _nm_probe "www.akamai.com" || _nm_probe "www.fastly.com"; then
    _cdn_ok=true
  fi

  # ── Tier 3: domestic Russian endpoint (always reachable) ───────────────────
  local _domestic_ok=false
  if _nm_probe "www.yandex.ru" || _nm_probe "vk.com"; then
    _domestic_ok=true
  fi

  if "$_foreign_ok"; then
    # Foreign IPs reachable → no whitelist enforcement.
    echo "normal"
  elif "$_cdn_ok" || "$_domestic_ok"; then
    # Domestic/CDN OK but foreign IPs fail → either DPI throttle or whitelist.
    # Distinguish by trying a non-Russian foreign IP on a non-standard port.
    if _nm_probe "github.com"; then
      echo "dpi"       # GitHub reachable → not full whitelist, just throttling
    else
      echo "whitelist" # GitHub unreachable → likely full whitelist mode
    fi
  else
    # Nothing reachable → network down or complete isolation.
    echo "unknown"
  fi
}
