#!/usr/bin/env bash
# lib/notify.sh — Telegram Bot notification helper
#
# Usage: source lib/notify.sh, then call: notify_send "HTML message"
# Requires TG_BOT_TOKEN and TG_CHAT_ID in environment.
# Silently no-ops when either var is unset — safe to source unconditionally.

notify_send() {
  local msg="$1"
  [[ -n "${TG_BOT_TOKEN:-}" && -n "${TG_CHAT_ID:-}" ]] || return 0
  curl -sS --max-time 10 \
    "https://api.telegram.org/bot${TG_BOT_TOKEN}/sendMessage" \
    --data-urlencode "chat_id=${TG_CHAT_ID}" \
    --data-urlencode "text=${msg}" \
    -d "parse_mode=HTML" \
    > /dev/null 2>&1 || true
}
