#!/usr/bin/env bash
# Run on the server after generate-secrets.sh.
# Sets up nginx vhost for the credentials page + SSL + firewall rules.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

# shellcheck source=lib/log.sh
source "${SCRIPT_DIR}/lib/log.sh"

[[ $EUID -eq 0 ]] || { log_error "Run as root"; exit 1; }
[[ -f "$SCRIPT_DIR/.env" ]] || { log_error ".env not found — run generate-secrets.sh first"; exit 1; }

# Load credentials
set -a; source "$SCRIPT_DIR/.env"; set +a

[[ -n "${CREDENTIALS_DOMAIN:-}" ]] || { log_error "CREDENTIALS_DOMAIN is missing in .env"; exit 1; }
[[ -n "${PAGE_TOKEN:-}" ]]        || { log_error "PAGE_TOKEN is missing — re-run generate-secrets.sh"; exit 1; }

# Which optional profiles are enabled. Default to all services when
# COMPOSE_PROFILES is absent (existing deployments without the variable).
COMPOSE_PROFILES="${COMPOSE_PROFILES:-xray,ikev2,wireguard,monitoring}"
_profile_enabled() { [[ ",$COMPOSE_PROFILES," == *",$1,"* ]]; }

DOMAIN="${CREDENTIALS_DOMAIN}"
WEBROOT="${CREDENTIALS_WEBROOT:-/var/www/vpn}"
VHOST_PATH="${NGINX_VHOST_PATH:-/etc/nginx/sites-available/vpn}"

# Install tools
apt-get update -q
apt-get install -y --quiet certbot python3-certbot-nginx gettext-base fail2ban build-essential libnginx-mod-stream

# Persist host IP forwarding — required for IKEv2 traffic routing.
# Docker enables ip_forward at runtime but doesn't persist it; without this
# a reboot before Docker starts leaves forwarding off and VPN traffic is dropped.
echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/99-hogen-vpn.conf
sysctl -w net.ipv4.ip_forward=1

# Harden firewall defaults before opening specific ports.
# Explicit defaults make this script idempotent regardless of any prior UFW state
# (e.g., a server that previously ran 'ufw default allow incoming').
ufw default deny incoming
ufw default allow outgoing

# Open firewall — SSH first to prevent lockout
ufw allow OpenSSH comment "SSH"
ufw allow 80/tcp   comment "HTTP"
ufw allow 443/tcp  comment "HTTPS"
ufw allow 2083/tcp comment "MTProxy"
_profile_enabled xray      && ufw allow 443/tcp   comment "HTTPS+VLESS via nginx stream"
_profile_enabled hysteria2 && ufw allow 443/udp   comment "Hysteria2 QUIC"
_profile_enabled ikev2     && ufw allow 500/udp  comment "IKEv2"
_profile_enabled ikev2     && ufw allow 4500/udp comment "IKEv2 NAT-T"
_profile_enabled wireguard && ufw allow 51820/udp comment "WireGuard"
ufw --force enable

# ── Active-probe countermeasures (TTL-based prober rejection) ─────────────────
# Russian TSPU active probers are Linux systems.  Their spoofed probe packets
# arrive at a DigitalOcean EU/US node with TTL ≤ ~57 (≤64 on origin, minus hops).
# Legitimate clients (Windows/iOS, TTL=128; macOS, TTL=64) arrive at 110–120 (Win)
# or 49–56 (macOS).  We use a conservative threshold (default 45) to catch only
# probers whose packets arrive with very low TTL while preserving all Windows/iOS
# clients and most macOS/Linux clients.
#
# Empirical result from proxies.md §3.6: servers WITH these rules survived 18 days;
# servers WITHOUT were blocked within minutes-to-hours of first client connection.
#
# The LOG rule feeds fail2ban (hogen-ttl-probe jail → 7-day ban on 2 hits).

TTL_THRESHOLD="${TTL_PROBE_THRESHOLD:-45}"
BEFORE_RULES="/etc/ufw/before.rules"
MODULES_LOAD="/etc/modules-load.d/hogen-vpn.conf"

# Load kernel modules required for the rules.
modprobe xt_ttl    2>/dev/null || true
modprobe xt_recent ip_list_tot=4096 ip_pkt_list_tot=50 2>/dev/null || true

# Persist module loading across reboots.
grep -qxF "xt_ttl"    "$MODULES_LOAD" 2>/dev/null || echo "xt_ttl"    >> "$MODULES_LOAD"
grep -qxF "xt_recent" "$MODULES_LOAD" 2>/dev/null || echo "xt_recent" >> "$MODULES_LOAD"

if ! grep -qF "hogen-vpn-ttl-probe" "$BEFORE_RULES" 2>/dev/null; then
  # Insert rules immediately before the first COMMIT in *filter.
  # awk -v thr=N passes the threshold as an awk variable.
  awk -v thr="$TTL_THRESHOLD" '
  /^COMMIT$/ && !done {
    print "# hogen-vpn-ttl-probe: reject low-TTL active-probe packets on VPN ports"
    print "-A ufw-before-input -p tcp -m multiport --dports 443,2083,8443 -m ttl --ttl-lt " thr " -m limit --limit 10/min --limit-burst 20 -j LOG --log-prefix \"[hogen-probe] \" --log-level 4"
    print "-A ufw-before-input -p tcp -m multiport --dports 443,2083,8443 -m ttl --ttl-lt " thr " -j DROP"
    print "-A ufw-before-input -p udp -m multiport --dports 500,4500,51820 -m ttl --ttl-lt " thr " -m limit --limit 10/min --limit-burst 20 -j LOG --log-prefix \"[hogen-probe] \" --log-level 4"
    print "-A ufw-before-input -p udp -m multiport --dports 500,4500,51820 -m ttl --ttl-lt " thr " -j DROP"
    print "# hogen-vpn-rate-limit: drop IPs opening >20 new connections to VLESS port in 60 s"
    print "-A ufw-before-input -p tcp --dport 8443 -m conntrack --ctstate NEW -m recent --set --name VLESS_FLOOD"
    print "-A ufw-before-input -p tcp --dport 8443 -m conntrack --ctstate NEW -m recent --update --seconds 60 --hitcount 20 --name VLESS_FLOOD -j DROP"
    done=1
  }
  { print }
  ' "$BEFORE_RULES" > "${BEFORE_RULES}.tmp" && mv "${BEFORE_RULES}.tmp" "$BEFORE_RULES"
  ufw reload
fi

# Generate HTML credentials page (written to $WEBROOT/$PAGE_TOKEN/)
"$SCRIPT_DIR/render-credentials-page.sh" "$WEBROOT"

# Install nginx Basic Auth credentials (admin / PAGE_TOKEN) for the Grafana and
# WGDashboard reverse proxies.
HTPASSWD_HASH=$(openssl passwd -apr1 "${PAGE_TOKEN}")
printf 'admin:%s\n' "$HTPASSWD_HASH" > /etc/nginx/.htpasswd-proxy
chmod 640 /etc/nginx/.htpasswd-proxy
chown root:www-data /etc/nginx/.htpasswd-proxy

# --- SSL certificate (certbot --webroot) --------------------------------------
# foovoo.dev MUST be deployed first — its gate.foovoo.dev.conf provides the
# port-80 ACME webroot handler at /var/www/vpn.  This script assumes that vhost
# is already in place and nginx is running.
#
# certonly --webroot issues the cert without touching the nginx config, so
# render-nginx-vhost.sh on subsequent deploys will never overwrite SSL settings.
mkdir -p "${WEBROOT}/.well-known/acme-challenge"

if [[ -n "${LETSENCRYPT_EMAIL:-}" ]]; then
  CERTBOT_EMAIL_ARGS=(--email "$LETSENCRYPT_EMAIL" --no-eff-email)
else
  log_warn "LETSENCRYPT_EMAIL not set — certificate expiry notifications disabled"
  CERTBOT_EMAIL_ARGS=(--register-unsafely-without-email)
fi

certbot certonly --webroot -w "${WEBROOT}" \
  -d "$DOMAIN" --non-interactive --agree-tos "${CERTBOT_EMAIL_ARGS[@]}"

# Phase 2: render the full vhost (port-443 with the new cert)
export CREDENTIALS_DOMAIN WEBROOT
envsubst '${CREDENTIALS_DOMAIN}${WEBROOT}${PAGE_TOKEN}' \
  < "$SCRIPT_DIR/web/nginx-vhost.conf.template" \
  > "$VHOST_PATH"
nginx -t
systemctl reload nginx

# ── nginx stream SNI routing (TCP port 443 → Xray or vhost) ──────────────────
# Delegated to render-nginx-stream.sh for idempotent, redeploy-safe behaviour.
"${SCRIPT_DIR}/render-nginx-stream.sh"

# Configure and enable fail2ban
mkdir -p /etc/fail2ban/jail.d /etc/fail2ban/filter.d
cp "$SCRIPT_DIR/fail2ban/jail.d/hogen-vpn.conf"          /etc/fail2ban/jail.d/hogen-vpn.conf
cp "$SCRIPT_DIR/fail2ban/filter.d/nginx-path-probe.conf"  /etc/fail2ban/filter.d/nginx-path-probe.conf
cp "$SCRIPT_DIR/fail2ban/filter.d/hogen-ttl-probe.conf"   /etc/fail2ban/filter.d/hogen-ttl-probe.conf
systemctl enable --now fail2ban
fail2ban-client reload || true

# Install Docker Compose auto-start service
command -v docker >/dev/null || { log_error "docker not found in PATH — install Docker Engine first"; exit 1; }
DOCKER_BIN="$(command -v docker)"
AUTOSTART_SERVICE_PATH="/etc/systemd/system/hogen-vpn.service"
cat > "$AUTOSTART_SERVICE_PATH" <<EOF
[Unit]
Description=hogen-vpn VPN stack (Docker Compose)
Documentation=file://${SCRIPT_DIR}/README.md
After=docker.service network-online.target
Requires=docker.service
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
WorkingDirectory=${SCRIPT_DIR}
ExecStart=${DOCKER_BIN} compose up -d --remove-orphans
ExecStop=${DOCKER_BIN} compose stop
TimeoutStartSec=120
TimeoutStopSec=30

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable --now hogen-vpn.service
log_info "Docker stack auto-start enabled (hogen-vpn.service)."

ROTATION_SERVICE_PATH="/etc/systemd/system/vpn-reality-cover-rotate.service"
ROTATION_TIMER_PATH="/etc/systemd/system/vpn-reality-cover-rotate.timer"
ROTATION_INTERVAL="${XRAY_ROTATE_MINS:-0}"
ROTATION_REASON=""

if [[ -z "${XRAY_COVER_DOMAINS:-}" ]]; then
  ROTATION_REASON="XRAY_COVER_DOMAINS is missing in .env. Regenerate secrets or add the cover-domain pool before enabling rotation."
elif ! [[ "$ROTATION_INTERVAL" =~ ^[0-9]+$ ]]; then
  ROTATION_REASON="XRAY_ROTATE_MINS must be an integer, got '${ROTATION_INTERVAL}'."
elif (( ROTATION_INTERVAL > 0 )); then
  cat > "$ROTATION_SERVICE_PATH" <<EOF
[Unit]
Description=Rotate Xray REALITY cover domain
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
WorkingDirectory=${SCRIPT_DIR}
ExecStart=${SCRIPT_DIR}/rotate-reality-cover.sh
TimeoutStartSec=120
EOF

  cat > "$ROTATION_TIMER_PATH" <<EOF
[Unit]
Description=Rotate Xray REALITY cover domain every ${ROTATION_INTERVAL} minutes

[Timer]
OnBootSec=15m
OnUnitActiveSec=${ROTATION_INTERVAL}min
RandomizedDelaySec=3min
Persistent=true
Unit=vpn-reality-cover-rotate.service

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now vpn-reality-cover-rotate.timer
  log_ok "REALITY cover rotation enabled every ${ROTATION_INTERVAL} minutes."
else
  ROTATION_REASON="REALITY cover rotation is disabled (XRAY_ROTATE_MINS=${ROTATION_INTERVAL})."
fi

if [[ -n "$ROTATION_REASON" ]]; then
  if systemctl list-unit-files vpn-reality-cover-rotate.timer --no-legend 2>/dev/null | grep -q '^vpn-reality-cover-rotate.timer'; then
    systemctl disable --now vpn-reality-cover-rotate.timer
  fi
  rm -f "$ROTATION_SERVICE_PATH" "$ROTATION_TIMER_PATH"
  systemctl daemon-reload
  log_warn "$ROTATION_REASON"
fi

# --- MTProxy rotation timer ---
MTG_SERVICE_PATH="/etc/systemd/system/vpn-mtg-rotate.service"
MTG_TIMER_PATH="/etc/systemd/system/vpn-mtg-rotate.timer"
MTG_INTERVAL="${MTG_ROTATE_MINS:-0}"
MTG_REASON=""

# Choose rotation script based on active MTProxy backend
if _profile_enabled telemt; then
  MTG_ROTATE_SCRIPT="${SCRIPT_DIR}/rotate-telemt-cover.sh"
else
  MTG_ROTATE_SCRIPT="${SCRIPT_DIR}/rotate-mtg-cover.sh"
fi

if [[ -z "${MTG_COVER_DOMAINS:-}" ]]; then
  MTG_REASON="MTG_COVER_DOMAINS is missing in .env. Regenerate secrets before enabling MTProxy rotation."
elif ! [[ "$MTG_INTERVAL" =~ ^[0-9]+$ ]]; then
  MTG_REASON="MTG_ROTATE_MINS must be an integer, got '${MTG_INTERVAL}'."
elif (( MTG_INTERVAL > 0 )); then
  cat > "$MTG_SERVICE_PATH" <<EOF
[Unit]
Description=Rotate MTProxy FakeTLS cover domain
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
WorkingDirectory=${SCRIPT_DIR}
ExecStart=${MTG_ROTATE_SCRIPT}
TimeoutStartSec=120
EOF

  cat > "$MTG_TIMER_PATH" <<EOF
[Unit]
Description=Rotate MTProxy FakeTLS cover domain every ${MTG_INTERVAL} minutes

[Timer]
OnBootSec=15m
OnUnitActiveSec=${MTG_INTERVAL}min
RandomizedDelaySec=3min
Persistent=true
Unit=vpn-mtg-rotate.service

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now vpn-mtg-rotate.timer
  log_ok "MTProxy cover rotation enabled every ${MTG_INTERVAL} minutes."
else
  MTG_REASON="MTProxy cover rotation is disabled (MTG_ROTATE_MINS=${MTG_INTERVAL})."
fi

if [[ -n "$MTG_REASON" ]]; then
  if systemctl list-unit-files vpn-mtg-rotate.timer --no-legend 2>/dev/null | grep -q '^vpn-mtg-rotate.timer'; then
    systemctl disable --now vpn-mtg-rotate.timer
  fi
  rm -f "$MTG_SERVICE_PATH" "$MTG_TIMER_PATH"
  systemctl daemon-reload
  log_warn "$MTG_REASON"
fi

# Install health-check timer (generates /check status page every 60 s)
CHECK_SERVICE_PATH="/etc/systemd/system/vpn-health-check.service"
CHECK_TIMER_PATH="/etc/systemd/system/vpn-health-check.timer"

cat > "$CHECK_SERVICE_PATH" <<EOF
[Unit]
Description=hogen-vpn health-check status page
After=docker.service hogen-vpn.service
Wants=docker.service

[Service]
Type=oneshot
WorkingDirectory=${SCRIPT_DIR}
ExecStart=${SCRIPT_DIR}/check.sh
TimeoutStartSec=30
EOF

cat > "$CHECK_TIMER_PATH" <<EOF
[Unit]
Description=Run hogen-vpn health-check every 60 seconds

[Timer]
OnBootSec=30s
OnUnitActiveSec=60s
RandomizedDelaySec=5s
Persistent=true
Unit=vpn-health-check.service

[Install]
WantedBy=timers.target
EOF

systemctl daemon-reload
systemctl enable --now vpn-health-check.timer
# Run once immediately so /check is populated before first 60 s tick
"${SCRIPT_DIR}/check.sh" || true
log_ok "Health-check monitoring enabled (vpn-health-check.timer)."

# --- Monitoring stack (Prometheus + cAdvisor + Grafana) -----------------------
# All three run as Docker Compose services defined in docker-compose.yml.
# No host-level install needed — they start with 'docker compose up -d'.
# Grafana is served at /grafana/ via the nginx vhost rendered above.
systemctl reload nginx

log_ok ""
log_ok "Done."
log_ok "Credentials page: https://${DOMAIN}/${PAGE_TOKEN}/"
log_info "Status page (SSH): ssh user@${DOMAIN} curl -s http://127.0.0.1:9000/check/status.json"
log_info "Share the credentials URL — it is the only credential needed."
log_info ""

if _profile_enabled monitoring; then
  log_ok "Monitoring stack ready: Grafana at https://${DOMAIN}/grafana/"
  log_info "  nginx auth:   admin / PAGE_TOKEN"
  log_info "  Grafana auth: admin / PAGE_TOKEN  (initial; change via Grafana UI)"
  log_info "  Recommended dashboard: import ID 193 (Docker Monitoring with cAdvisor) from grafana.com/dashboards"
fi
if _profile_enabled wireguard; then
  log_info "WGDashboard:  https://${DOMAIN}/wg-dash/  (nginx: admin/PAGE_TOKEN → wgd: admin/admin, change on first login)"
fi

log_info "View via CLI: ./vpn-logs.sh --url"
