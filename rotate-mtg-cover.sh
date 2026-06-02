#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/.env"
WEBROOT="${WEBROOT:-/var/www/vpn}"

# shellcheck source=lib/log.sh
source "${SCRIPT_DIR}/lib/log.sh"

[[ -f "$ENV_FILE" ]] || { log_error ".env not found — run generate-secrets.sh first"; exit 1; }

set -a; source "$ENV_FILE"; set +a

[[ -n "${MTG_SECRET:-}" ]]       || { log_error "MTG_SECRET is missing"; exit 1; }
[[ -n "${MTG_PORT:-}" ]]         || { log_error "MTG_PORT is missing"; exit 1; }
[[ -n "${MTG_LINK:-}" ]]         || { log_error "MTG_LINK is missing"; exit 1; }
[[ -n "${SERVER_IP:-}" ]]        || { log_error "SERVER_IP is missing"; exit 1; }

MTG_COVER_DOMAINS="${MTG_COVER_DOMAINS:-${XRAY_COVER_DOMAINS:-}}"
MTG_COVER_DOMAIN="${MTG_COVER_DOMAIN:-${XRAY_SNI:-}}"
MTG_ROTATE_MINS="${MTG_ROTATE_MINS:-30}"
XRAY_ROTATE_MINS="${XRAY_ROTATE_MINS:-30}"

[[ -n "$MTG_COVER_DOMAINS" ]] || { log_error "MTG_COVER_DOMAINS is missing"; exit 1; }
[[ -n "$MTG_COVER_DOMAIN" ]]  || { log_error "MTG_COVER_DOMAIN is missing"; exit 1; }

CURRENT_MTG_DOMAIN="$MTG_COVER_DOMAIN"
IFS=',' read -r -a MTG_DOMAIN_POOL <<< "$MTG_COVER_DOMAINS"

MTG_CANDIDATES=()
for D in "${MTG_DOMAIN_POOL[@]}"; do
  [[ -n "$D" && "$D" != "$CURRENT_MTG_DOMAIN" ]] && MTG_CANDIDATES+=("$D")
done

if (( ${#MTG_CANDIDATES[@]} > 0 )); then
  NEXT_MTG_DOMAIN="${MTG_CANDIDATES[$RANDOM % ${#MTG_CANDIDATES[@]}]}"
else
  NEXT_MTG_DOMAIN="$CURRENT_MTG_DOMAIN"
fi

MTG_SECRET=$(docker run --rm nineseconds/mtg:2 generate-secret "$NEXT_MTG_DOMAIN")
[[ "$MTG_SECRET" =~ ^ee[0-9a-f]{34,}$ ]] || {
  log_error "MTProxy secret has unexpected format (expected ee<32-hex-key><domain-hex>): '${MTG_SECRET:0:40}'"
  exit 1
}

MTG_COVER_DOMAIN="$NEXT_MTG_DOMAIN"
MTG_LINK="https://t.me/proxy?server=${SERVER_IP}&port=${MTG_PORT}&secret=${MTG_SECRET}"

mkdir -p "${SCRIPT_DIR}/mtg"
cat > "${SCRIPT_DIR}/mtg/config.toml" <<EOF
secret = "${MTG_SECRET}"
bind-to = "0.0.0.0:3128"
EOF
chmod 600 "${SCRIPT_DIR}/mtg/config.toml"

# Preserve ALL existing .env variables and only replace the 3 that change on
# rotation (MTG_COVER_DOMAIN, MTG_SECRET, MTG_LINK).  The previous heredoc
# approach silently dropped any variables it didn't know about (WireGuard,
# Hysteria2, CF Tunnel, COMPOSE_PROFILES, …) causing data loss on the next run.
TMP_ENV=$(mktemp "${ENV_FILE}.XXXXXX")
chmod 600 "$TMP_ENV"
trap 'rm -f "$TMP_ENV"' EXIT
grep -v -E '^(MTG_COVER_DOMAIN|MTG_SECRET|MTG_LINK)=' "$ENV_FILE" > "$TMP_ENV"
printf 'MTG_COVER_DOMAIN=%s\n'  "$MTG_COVER_DOMAIN"  >> "$TMP_ENV"
printf 'MTG_SECRET=%s\n'        "$MTG_SECRET"         >> "$TMP_ENV"
printf 'MTG_LINK="%s"\n'        "$MTG_LINK"           >> "$TMP_ENV"
mv "$TMP_ENV" "$ENV_FILE"

"$SCRIPT_DIR/render-credentials-page.sh" "$WEBROOT"

docker compose -f "${SCRIPT_DIR}/docker-compose.yml" up -d --force-recreate mtg >/dev/null

date '+%Y-%m-%d %H:%M %Z' > "${SCRIPT_DIR}/.last_mtg_rotation"

log_ok "MTProxy fingerprint: ${CURRENT_MTG_DOMAIN} → ${MTG_COVER_DOMAIN}"
