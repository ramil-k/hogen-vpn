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

# ── prune systemd units whose script this repo no longer ships ────────────────
# rsync --delete above keeps ${DEPLOY_REMOTE_DIR} honest, but systemd units live
# in /etc/systemd/system and are outside the rsync root, so nothing has ever
# cleaned them up. When 3156204 stripped this repo to telemt-only, the scripts
# went away and their units stayed behind, firing forever against paths that no
# longer exist. Measured on the gate 2026-07-27, three units had been failing
# since that strip — vpn-health-check alone was executing every ~64s, roughly
# 1,340 failed runs a day, and it was the single largest source of error lines
# on the host. Nothing alerted, because nothing was watching for it.
#
# Safety: a unit is only touched when BOTH hold — its ExecStart points inside
# ${DEPLOY_REMOTE_DIR} (so it belongs to this deployment and not to some
# unrelated vpn-* unit), AND that path no longer exists. A unit whose script is
# still shipped is never modified.
log_info "Pruning orphaned systemd units..."
ssh "${SSH_OPTS[@]}" "$DEPLOY_HOST" "bash -s -- ${DEPLOY_REMOTE_DIR}" <<'REMOTE_PRUNE'
set -euo pipefail
remote_dir="${1:?remote dir required}"
shopt -s nullglob

pruned=0
for unit_file in /etc/systemd/system/vpn-*.service; do
	unit="$(basename "$unit_file" .service)"

	exec_path="$(systemctl show "${unit}.service" -p ExecStart --value 2>/dev/null \
		| sed -n 's/.*path=\([^ ;]*\).*/\1/p' | head -1)"
	[[ -n "$exec_path" ]] || continue

	# belongs to this deployment?
	case "$exec_path" in
		"$remote_dir"/*) ;;
		*) continue ;;
	esac

	# still shipped? then it is not an orphan
	[[ -e "$exec_path" ]] && continue

	echo "  orphan: ${unit} -> ${exec_path} (missing)"
	systemctl disable --now "${unit}.timer"   >/dev/null 2>&1 || true
	systemctl disable --now "${unit}.service" >/dev/null 2>&1 || true
	rm -f "/etc/systemd/system/${unit}.timer" "/etc/systemd/system/${unit}.service"
	systemctl reset-failed "${unit}.service"  >/dev/null 2>&1 || true
	pruned=$((pruned + 1))
done

if (( pruned > 0 )); then
	systemctl daemon-reload
	echo "  pruned ${pruned} orphaned unit(s)"
else
	echo "  none"
fi
REMOTE_PRUNE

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
