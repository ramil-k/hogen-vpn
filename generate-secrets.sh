#!/usr/bin/env bash
# generate-secrets.sh — generate telemt MTProxy credentials.
#
# Usage:
#   ./generate-secrets.sh <SERVER_IP> [options]
#
# Options:
#   --force     Remove existing .env and regenerate all secrets.
#               WARNING: breaks all connected Telegram proxy clients.
#   --dry-run   Preview what would happen without writing any files.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/log.sh
source "${SCRIPT_DIR}/lib/log.sh"

SERVER_IP=""
FORCE=false
DRY_RUN=false

for arg in "$@"; do
  case "$arg" in
    --force)   FORCE=true ;;
    --dry-run) DRY_RUN=true ;;
    -*)
      echo "Usage: $0 <SERVER_IP> [--force] [--dry-run]" >&2
      exit 1
      ;;
    *)
      [[ -z "$SERVER_IP" ]] && SERVER_IP="$arg"
      ;;
  esac
done

if [[ -z "$SERVER_IP" ]]; then
  echo "Usage: $0 <SERVER_IP> [--force] [--dry-run]"
  echo ""
  echo "  --force     Remove existing .env and regenerate all secrets."
  echo "              WARNING: breaks all connected Telegram proxy clients."
  echo "  --dry-run   Preview what would happen without writing any files."
  echo "Example: $0 139.59.135.189"
  exit 1
fi

if [[ -f "${SCRIPT_DIR}/.env" ]]; then
  if [[ "$FORCE" == true ]]; then
    if [[ "$DRY_RUN" == true ]]; then
      log_warn "[dry-run] Would remove existing .env and regenerate all secrets."
    else
      log_warn "--force: removing existing .env — all secrets will be regenerated."
      log_warn "All connected clients will need to re-import credentials."
      rm -f "${SCRIPT_DIR}/.env"
    fi
  elif [[ "$DRY_RUN" == false ]]; then
    log_error ".env already exists. Delete it first, or run: $0 --force $SERVER_IP"
    log_info  "To regenerate telemt secrets only: ./setup-telemt.sh --force"
    exit 1
  fi
fi

if [[ "$DRY_RUN" == false ]]; then
  command -v docker  >/dev/null 2>&1 || { log_error "docker is not installed"; exit 1; }
fi

_SETUP_FLAGS=()
[[ "$FORCE"    == true ]] && _SETUP_FLAGS+=(--force)
[[ "$DRY_RUN"  == true ]] && _SETUP_FLAGS+=(--dry-run)

if [[ "$DRY_RUN" == true ]]; then
  log_info "[dry-run] Would write .env:"
  log_info "           SERVER_IP=${SERVER_IP}"
  log_info "           COMPOSE_PROFILES=telemt"
  log_info "[dry-run] Would run: setup-telemt.sh"
  log_ok   "Dry-run complete — no files written."
  exit 0
fi

log_info "Pulling telemt image..."
docker pull --quiet ghcr.io/telemt/telemt:latest >/dev/null

printf 'SERVER_IP=%s\n'        "$SERVER_IP" > "${SCRIPT_DIR}/.env"
printf 'COMPOSE_PROFILES=%s\n' "telemt"     >> "${SCRIPT_DIR}/.env"
chmod 600 "${SCRIPT_DIR}/.env"

"${SCRIPT_DIR}/setup-telemt.sh" ${_SETUP_FLAGS[@]+"${_SETUP_FLAGS[@]}"}

set -a; source "${SCRIPT_DIR}/.env"; set +a

log_ok ""
log_ok "Done. Files written:"
log_ok "  .env                 — credentials (COMPOSE_PROFILES=telemt)"
log_ok "  telemt/config.toml   — telemt MTProxy config"
log_ok ""
log_ok "MTProxy cover domain:  ${MTG_COVER_DOMAIN}"
log_ok ""
log_info "Next: docker compose up -d"
