#!/usr/bin/env bash
# Integration test for rotate-reality-cover.sh
# Tests: domain selection, TLS availability checks, .env update, config render.
# Skips docker compose restart (no Docker required).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

PASS=0
FAIL=0
report() {
  local status="$1" name="$2"
  if [[ "$status" == "PASS" ]]; then
    PASS=$((PASS + 1))
    echo "  ✅ $name"
  else
    FAIL=$((FAIL + 1))
    echo "  ❌ $name"
  fi
}

perm_of() {
  stat -f '%Lp' "$1" 2>/dev/null || stat -c '%a' "$1" 2>/dev/null || echo "unknown"
}

# ---------------------------------------------------------------------------
# Setup: copy project into temp dir and create a mock .env
# ---------------------------------------------------------------------------
cp "$SCRIPT_DIR/render-xray-config.sh" "$WORK_DIR/"
cp "$SCRIPT_DIR/render-credentials-page.sh" "$WORK_DIR/"
cp "$SCRIPT_DIR/setup-xray.sh" "$WORK_DIR/"
cp -r "$SCRIPT_DIR/lib" "$WORK_DIR/"
cp -r "$SCRIPT_DIR/web" "$WORK_DIR/"
chmod +x "$WORK_DIR/render-xray-config.sh" "$WORK_DIR/render-credentials-page.sh" "$WORK_DIR/setup-xray.sh"
cp "$SCRIPT_DIR/rotate-reality-cover.sh" "$WORK_DIR/"
chmod +x "$WORK_DIR/rotate-reality-cover.sh"

# Mock docker binary — intercepts compose restarts and mtg secret generation
mkdir -p "$WORK_DIR/bin"
cat > "$WORK_DIR/bin/docker" <<'MOCKEOF'
#!/usr/bin/env bash
case "${1:-}" in
  compose) exit 0 ;;
  run)
    if [[ "${3:-}" == "ghcr.io/xtls/xray-core:26.3.27" && "${4:-}" == "x25519" ]]; then
      cat <<'EOF'
Private key: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
Public key:  BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
EOF
      exit 0
    fi
    if [[ "${3:-}" == "nineseconds/mtg:2" && "${4:-}" == "generate-secret" ]]; then
      DOMAIN="${5:-google.com}"
      # Produce a realistic ee<hex> secret: ee + SHA-256(domain) truncated to 60 hex chars
      HEX=$(printf '%s' "$DOMAIN" | openssl dgst -sha256 | awk '{print $2}' | head -c 60)
      printf 'ee%s\n' "$HEX"
      exit 0
    fi
    ;;
esac
echo "Mock docker: unhandled: $*" >&2
exit 0
MOCKEOF
chmod +x "$WORK_DIR/bin/docker"
export PATH="$WORK_DIR/bin:$PATH"

MOCK_DOMAINS="www.microsoft.com,www.cloudflare.com,github.com,www.google.com,www.apple.com"
MOCK_MTG_DOMAINS="web.telegram.org,www.google.com,www.yandex.ru"

write_mock_env() {
  local sni="${1:-www.microsoft.com}"
  cat > "$WORK_DIR/.env" <<EOF
SERVER_IP=1.2.3.4
COMPOSE_PROFILES=xray,ikev2,mtproxy-mtg
MTG_SECRET=ee00000000000000000000000000000000676f6f676c652e636f6d
MTG_PORT=2083
MTG_COVER_DOMAIN=web.telegram.org
MTG_COVER_DOMAINS=${MOCK_MTG_DOMAINS}
MTG_LINK="https://t.me/proxy?server=1.2.3.4&port=2083&secret=ee00000000000000000000000000000000676f6f676c652e636f6d"
MTG_ROTATE_MINS=30
XRAY_UUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
XRAY_PRIVATE_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
XRAY_PUBLIC_KEY=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
XRAY_SHORT_ID=abcdef0123456789
XRAY_SNI=${sni}
XRAY_DEST=${sni}:443
XRAY_COVER_DOMAINS=${MOCK_DOMAINS}
XRAY_ROTATE_MINS=30
VLESS_URI="vless://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee@1.2.3.4:8443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${sni}&fp=chrome&pbk=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=&sid=abcdef0123456789&type=tcp#VPN"
IKE_PSK="bW9ja2lrZXBzazEyMzQ1Njc4OTAxMjM0"
IKE_USER=vpnuser
IKE_PASSWORD=mockikepass
PAGE_USER=admin
PAGE_PASSWORD=testpass1234
PAGE_TOKEN=abcdef1234567890abcdef1234567890
CREDENTIALS_DOMAIN=vpn.example.com
CREDENTIALS_WEBROOT=/var/www/vpn
WG_PORT=51820
WG_SERVER_PUBLIC_KEY=serverpub
WG_CLIENT_PRIVATE_KEY=clientpriv
WG_CLIENT_IP=10.13.13.2
WG_PSK=wgpsk
EOF
}

mkdir -p "$WORK_DIR/xray" "$WORK_DIR/mtg"

echo ""
echo "=== Test 1: Domain changes after rotation ==="
write_mock_env "www.microsoft.com"
WEBROOT="$WORK_DIR/webroot"
mkdir -p "$WEBROOT"
(cd "$WORK_DIR" && WEBROOT="$WEBROOT" bash rotate-reality-cover.sh 2>&1) || true
NEW_SNI=$(grep '^XRAY_SNI=' "$WORK_DIR/.env" | cut -d= -f2)
if [[ "$NEW_SNI" != "www.microsoft.com" && -n "$NEW_SNI" ]]; then
  report PASS "SNI changed from www.microsoft.com to $NEW_SNI"
else
  report FAIL "SNI did not change (still $NEW_SNI)"
fi

echo ""
echo "=== Test 2: .env is updated consistently ==="
ENV_DEST=$(grep '^XRAY_DEST=' "$WORK_DIR/.env" | cut -d= -f2)
if [[ "$ENV_DEST" == "${NEW_SNI}:443" ]]; then
  report PASS "XRAY_DEST matches new SNI (${ENV_DEST})"
else
  report FAIL "XRAY_DEST mismatch: expected ${NEW_SNI}:443, got ${ENV_DEST}"
fi

VLESS=$(grep '^VLESS_URI=' "$WORK_DIR/.env" | head -1)
if echo "$VLESS" | grep -q "sni=${NEW_SNI}"; then
  report PASS "VLESS_URI contains new SNI"
else
  report FAIL "VLESS_URI does not contain new SNI"
fi

echo ""
echo "=== Test 3: Xray config uses new SNI ==="
if [[ -f "$WORK_DIR/xray/config.json" ]]; then
  CFG_SNI=$(python3 -c "import json; c=json.load(open('$WORK_DIR/xray/config.json')); print(c['inbounds'][0]['streamSettings']['realitySettings']['serverNames'][0])")
  if [[ "$CFG_SNI" == "$NEW_SNI" ]]; then
    report PASS "xray/config.json serverNames = $CFG_SNI"
  else
    report FAIL "xray/config.json serverNames = $CFG_SNI, expected $NEW_SNI"
  fi
  CFG_DEST=$(python3 -c "import json; c=json.load(open('$WORK_DIR/xray/config.json')); print(c['inbounds'][0]['streamSettings']['realitySettings']['dest'])")
  if [[ "$CFG_DEST" == "${NEW_SNI}:443" ]]; then
    report PASS "xray/config.json dest = $CFG_DEST"
  else
    report FAIL "xray/config.json dest = $CFG_DEST, expected ${NEW_SNI}:443"
  fi
else
  report FAIL "xray/config.json was not generated"
fi

echo ""
echo "=== Test 4: Credentials page rendered with new SNI ==="
MOCK_TOKEN="abcdef1234567890abcdef1234567890"
if [[ -f "$WEBROOT/$MOCK_TOKEN/index.html" ]]; then
  if grep -q "$NEW_SNI" "$WEBROOT/$MOCK_TOKEN/index.html"; then
    report PASS "index.html contains new SNI (at token subdir)"
  else
    report FAIL "index.html does not contain new SNI"
  fi
else
  report FAIL "index.html was not generated"
fi

echo ""
echo "=== Test 5: .env file permissions ==="
PERMS=$(stat -f '%Lp' "$WORK_DIR/.env" 2>/dev/null || stat -c '%a' "$WORK_DIR/.env" 2>/dev/null)
if [[ "$PERMS" == "600" ]]; then
  report PASS ".env permissions = $PERMS"
else
  report FAIL ".env permissions = $PERMS, expected 600"
fi

echo ""
echo "=== Test 6: Multiple rotations never repeat previous domain ==="
SEEN_DOMAINS=()
ALL_UNIQUE=true
write_mock_env "www.microsoft.com"
for i in $(seq 1 8); do
  BEFORE=$(grep '^XRAY_SNI=' "$WORK_DIR/.env" | cut -d= -f2)
  (cd "$WORK_DIR" && WEBROOT="$WEBROOT" bash rotate-reality-cover.sh 2>&1) || true
  AFTER=$(grep '^XRAY_SNI=' "$WORK_DIR/.env" | cut -d= -f2)
  if [[ "$BEFORE" == "$AFTER" ]]; then
    ALL_UNIQUE=false
    break
  fi
  SEEN_DOMAINS+=("$AFTER")
done
if $ALL_UNIQUE; then
  report PASS "8 consecutive rotations always changed domain"
else
  report FAIL "A rotation kept the same domain"
fi

echo ""
echo "=== Test 7: Rotation fails gracefully with single domain ==="
cat > "$WORK_DIR/.env" <<'EOF'
SERVER_IP=1.2.3.4
COMPOSE_PROFILES=xray,ikev2,mtproxy-mtg
MTG_SECRET=ee00000000000000000000000000000000676f6f676c652e636f6d
MTG_PORT=2083
MTG_COVER_DOMAIN=web.telegram.org
MTG_COVER_DOMAINS=web.telegram.org,www.google.com,www.yandex.ru
MTG_LINK="https://t.me/proxy?server=1.2.3.4&port=2083&secret=ee00000000000000000000000000000000676f6f676c652e636f6d"
MTG_ROTATE_MINS=30
XRAY_UUID=aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee
XRAY_PRIVATE_KEY=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
XRAY_PUBLIC_KEY=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
XRAY_SHORT_ID=abcdef0123456789
XRAY_SNI=www.microsoft.com
XRAY_DEST=www.microsoft.com:443
XRAY_COVER_DOMAINS=www.microsoft.com
XRAY_ROTATE_MINS=30
VLESS_URI="vless://test@1.2.3.4:8443#VPN"
IKE_PSK="bW9ja2lrZXBzazEyMzQ1Njc4OTAxMjM0"
IKE_USER=vpnuser
IKE_PASSWORD=mockikepass
PAGE_USER=admin
PAGE_PASSWORD=testpass1234
PAGE_TOKEN=abcdef1234567890abcdef1234567890
CREDENTIALS_DOMAIN=vpn.example.com
CREDENTIALS_WEBROOT=/var/www/vpn
EOF
OUTPUT=$( (cd "$WORK_DIR" && WEBROOT="$WEBROOT" bash rotate-reality-cover.sh 2>&1) || true)
if echo "$OUTPUT" | grep -q "need at least two cover domains to rotate"; then
  report PASS "Single-domain pool rejected"
else
  report FAIL "Single-domain pool was not rejected: $OUTPUT"
fi

echo ""
echo "=== Test 8: TLS availability check runs on real domains ==="
write_mock_env "www.microsoft.com"
OUTPUT=$( (cd "$WORK_DIR" && WEBROOT="$WEBROOT" bash rotate-reality-cover.sh 2>&1) || true)
if echo "$OUTPUT" | grep -q "REALITY cover domain:"; then
  report PASS "Rotation succeeded with TLS check"
elif echo "$OUTPUT" | grep -q "no reachable cover domain found"; then
  report FAIL "All domains failed TLS check (network issue?)"
else
  report FAIL "Unexpected output: $OUTPUT"
fi

echo ""
echo "=== Test 9: XRAY_COVER_DOMAINS pool is preserved after rotation ==="
POOL_AFTER=$(grep '^XRAY_COVER_DOMAINS=' "$WORK_DIR/.env" | cut -d= -f2)
if [[ "$POOL_AFTER" == "$MOCK_DOMAINS" ]]; then
  report PASS "Domain pool unchanged after rotation"
else
  report FAIL "Domain pool changed: $POOL_AFTER (expected $MOCK_DOMAINS)"
fi

echo ""
echo "=== Test 10: CREDENTIALS_DOMAIN preserved after rotation ==="
write_mock_env "www.microsoft.com"
(cd "$WORK_DIR" && WEBROOT="$WEBROOT" bash rotate-reality-cover.sh 2>&1) || true
CREDS_DOMAIN=$(grep '^CREDENTIALS_DOMAIN=' "$WORK_DIR/.env" | cut -d= -f2)
if [[ "$CREDS_DOMAIN" == "vpn.example.com" ]]; then
  report PASS "CREDENTIALS_DOMAIN preserved after rotation"
else
  report FAIL "CREDENTIALS_DOMAIN lost after rotation (got: '${CREDS_DOMAIN}')"
fi

echo ""
echo "=== Test 11: xray/config.json permissions after render ==="
write_mock_env "www.microsoft.com"
(cd "$WORK_DIR" && bash render-xray-config.sh 2>&1) || true
CONFIG_PERMS=$(stat -f "%OLp" "$WORK_DIR/xray/config.json" 2>/dev/null \
  || stat -c "%a" "$WORK_DIR/xray/config.json" 2>/dev/null || echo "unknown")
if [[ "$CONFIG_PERMS" == "600" ]]; then
  report PASS "xray/config.json permissions = 600"
else
  report FAIL "xray/config.json permissions = $CONFIG_PERMS (expected 600)"
fi

echo ""
echo "=== Test 12: MTG_COVER_DOMAIN changes after rotation ==="
write_mock_env "www.microsoft.com"
(cd "$WORK_DIR" && WEBROOT="$WEBROOT" bash rotate-reality-cover.sh 2>&1) || true
NEW_MTG_DOMAIN=$(grep '^MTG_COVER_DOMAIN=' "$WORK_DIR/.env" | cut -d= -f2)
if [[ "$NEW_MTG_DOMAIN" != "web.telegram.org" && -n "$NEW_MTG_DOMAIN" ]]; then
  report PASS "MTG_COVER_DOMAIN changed from web.telegram.org to $NEW_MTG_DOMAIN"
else
  report FAIL "MTG_COVER_DOMAIN did not change (still '$NEW_MTG_DOMAIN')"
fi

echo ""
echo "=== Test 13: mtg/config.toml updated with new secret ==="
if [[ -f "$WORK_DIR/mtg/config.toml" ]]; then
  TOML_SECRET=$(grep '^secret' "$WORK_DIR/mtg/config.toml" | cut -d'"' -f2)
  ENV_MTG_SECRET=$(grep '^MTG_SECRET=' "$WORK_DIR/.env" | cut -d= -f2)
  if [[ -n "$TOML_SECRET" && "$TOML_SECRET" == "$ENV_MTG_SECRET" ]]; then
    report PASS "mtg/config.toml secret matches MTG_SECRET in .env ($TOML_SECRET)"
  else
    report FAIL "mtg/config.toml secret ('$TOML_SECRET') != MTG_SECRET ('$ENV_MTG_SECRET')"
  fi
else
  report FAIL "mtg/config.toml was not written"
fi

echo ""
echo "=== Test 14: MTG_COVER_DOMAINS pool preserved after rotation ==="
MTG_POOL_AFTER=$(grep '^MTG_COVER_DOMAINS=' "$WORK_DIR/.env" | cut -d= -f2)
if [[ "$MTG_POOL_AFTER" == "$MOCK_MTG_DOMAINS" ]]; then
  report PASS "MTG_COVER_DOMAINS pool unchanged after rotation"
else
  report FAIL "MTG_COVER_DOMAINS changed: '$MTG_POOL_AFTER' (expected '$MOCK_MTG_DOMAINS')"
fi

echo ""
echo "=== Test 15: MTG_LINK updated in .env ==="
NEW_MTG_SECRET=$(grep '^MTG_SECRET=' "$WORK_DIR/.env" | cut -d= -f2)
NEW_MTG_LINK=$(grep '^MTG_LINK=' "$WORK_DIR/.env" | head -1)
if echo "$NEW_MTG_LINK" | grep -qF "$NEW_MTG_SECRET"; then
  report PASS "MTG_LINK contains updated MTG_SECRET"
else
  report FAIL "MTG_LINK not updated: $NEW_MTG_LINK"
fi

echo ""
echo "=== Test 16: mtg/config.toml permissions = 600 ==="
MTG_PERMS=$(perm_of "$WORK_DIR/mtg/config.toml")
if [[ "$MTG_PERMS" == "600" ]]; then
  report PASS "mtg/config.toml permissions = 600"
else
  report FAIL "mtg/config.toml permissions = $MTG_PERMS (expected 600)"
fi

echo ""
echo "=== Test 17: Credentials page stays nginx-readable under umask 077 ==="
STRICT_WEBROOT="$WORK_DIR/webroot-strict"
write_mock_env "www.microsoft.com"
mkdir -p "$STRICT_WEBROOT"
(cd "$WORK_DIR" && umask 077 && bash render-credentials-page.sh "$STRICT_WEBROOT" >/dev/null 2>&1) || true
STRICT_TOKEN=$(grep '^PAGE_TOKEN=' "$WORK_DIR/.env" | cut -d= -f2)
STRICT_TOKEN_DIR="$STRICT_WEBROOT/$STRICT_TOKEN"
STRICT_DIR_PERMS=$(perm_of "$STRICT_TOKEN_DIR")
STRICT_INDEX_PERMS=$(perm_of "$STRICT_TOKEN_DIR/index.html")
STRICT_JS_PERMS=$(perm_of "$STRICT_TOKEN_DIR/credentials.js")
STRICT_WG_PERMS=$(perm_of "$STRICT_TOKEN_DIR/wg-client.conf")
if [[ "$STRICT_DIR_PERMS" =~ ^(750|755)$ ]] \
  && [[ "$STRICT_INDEX_PERMS" =~ ^(640|644)$ ]] \
  && [[ "$STRICT_JS_PERMS" =~ ^(640|644)$ ]] \
  && [[ "$STRICT_WG_PERMS" =~ ^(640|644)$ ]]; then
  report PASS "Token dir/files readable despite restrictive umask"
else
  report FAIL "Bad page perms under umask 077: dir=$STRICT_DIR_PERMS index=$STRICT_INDEX_PERMS js=$STRICT_JS_PERMS wg=$STRICT_WG_PERMS"
fi

echo ""
echo "=== Test 18: setup-xray skips unreachable initial cover domains ==="
cat > "$WORK_DIR/lib/cover-domains.sh" <<'EOF'
#!/usr/bin/env bash
COVER_DOMAINS=(
  "unreachable.invalid"
  "www.microsoft.com"
)
EOF
rm -f "$WORK_DIR/.env"
rm -rf "$WORK_DIR/xray"
if OUTPUT=$(cd "$WORK_DIR" && bash setup-xray.sh 1.2.3.4 2>&1); then
  SETUP_SNI=$(grep '^XRAY_SNI=' "$WORK_DIR/.env" | cut -d= -f2)
  if [[ "$SETUP_SNI" == "www.microsoft.com" ]]; then
    report PASS "setup-xray picked reachable initial cover domain"
  else
    report FAIL "setup-xray chose '$SETUP_SNI' instead of reachable domain"
  fi
else
  report FAIL "setup-xray failed to select reachable domain: $OUTPUT"
fi

echo ""
echo "======================================="
echo "Results: $PASS passed, $FAIL failed"
echo "======================================="
exit "$FAIL"
