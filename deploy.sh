#!/usr/bin/env bash
# deploy.sh — sync hogen-vpn scripts to VPS and restart telemt.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/log.sh
source "${SCRIPT_DIR}/lib/log.sh"

[[ -f "$(dirname "$0")/.deploy.env" ]] && source "$(dirname "$0")/.deploy.env"
DEPLOY_HOST="${DEPLOY_HOST:-root@gate.foovoo.dev}"
DEPLOY_REMOTE_DIR="${DEPLOY_REMOTE_DIR:-/opt/vpn}"
DEPLOY_KEY="${DEPLOY_KEY:-$HOME/.ssh/id_rsa}"

# StrictHostKeyChecking=yes requires the server's host key to already be in
# ~/.ssh/known_hosts. On the very first deploy, run once with:
#   ssh -o StrictHostKeyChecking=accept-new <DEPLOY_HOST> true
SSH_OPTS=(-i "$DEPLOY_KEY" -o StrictHostKeyChecking=yes)

rsync -az --delete -e "ssh ${SSH_OPTS[*]}" \
  --exclude='.env' \
  --exclude='telemt/' \
  --exclude='*.md' \
  ./ "${DEPLOY_HOST}:${DEPLOY_REMOTE_DIR}/"

ssh "${SSH_OPTS[@]}" "$DEPLOY_HOST" "chmod +x ${DEPLOY_REMOTE_DIR}/*.sh"

log_ok "Synced → ${DEPLOY_HOST}:${DEPLOY_REMOTE_DIR}"

# Only restart when .env already exists on the remote.
# On a fresh server (first deploy) .env is absent — print setup instructions.
if ssh "${SSH_OPTS[@]}" "$DEPLOY_HOST" "test -f ${DEPLOY_REMOTE_DIR}/.env" 2>/dev/null; then
  log_info "Restarting telemt..."
  ssh "${SSH_OPTS[@]}" "$DEPLOY_HOST" \
    "cd ${DEPLOY_REMOTE_DIR} && docker compose restart telemt"

  log_ok "Deploy complete."
else
  log_warn "No .env found on remote — skipping container restart."
  log_info "SSH to the server and run initial setup:"
  log_info "  ssh ${DEPLOY_HOST} 'cd ${DEPLOY_REMOTE_DIR} && ./generate-secrets.sh <SERVER_IP>'"
  log_ok "Scripts ready — waiting for initial setup on ${DEPLOY_HOST}."
fi
