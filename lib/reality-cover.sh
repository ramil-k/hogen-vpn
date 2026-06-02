#!/usr/bin/env bash
# lib/reality-cover.sh — helpers for selecting reachable REALITY cover domains.

FAILED_COVER_DOMAINS=()

check_domain_tls() {
  local domain="$1"
  # Prefer TLS 1.3 check (works on Linux with OpenSSL 1.1.1+)
  if curl --silent --max-time 5 --head "https://${domain}/" \
    --tlsv1.3 -o /dev/null 2>/dev/null; then
    return 0
  fi
  # Fallback: any successful TLS handshake (covers older curl/LibreSSL)
  curl --silent --max-time 5 --head "https://${domain}/" \
    -o /dev/null 2>/dev/null
}

pick_reachable_cover_domain() {
  local current_domain="$1"
  shift

  local candidates=() shuffled=() idx candidate
  FAILED_COVER_DOMAINS=()

  for candidate in "$@"; do
    [[ -n "$candidate" ]] || continue
    [[ -n "$current_domain" && "$candidate" == "$current_domain" ]] && continue
    candidates+=("$candidate")
  done

  while (( ${#candidates[@]} > 0 )); do
    idx=$(( RANDOM % ${#candidates[@]} ))
    shuffled+=("${candidates[$idx]}")
    candidates=("${candidates[@]:0:$idx}" "${candidates[@]:$((idx+1))}")
  done

  for candidate in "${shuffled[@]}"; do
    if check_domain_tls "$candidate"; then
      printf '%s\n' "$candidate"
      return 0
    fi
    FAILED_COVER_DOMAINS+=("$candidate")
  done

  return 1
}

# pick_reachable_cover_domain_tiered — whitelist-aware wrapper.
#
# Usage:
#   pick_reachable_cover_domain_tiered "$CURRENT_DOMAIN" "$COVER_DOMAIN_TIER" \
#       "${ROTATABLE_DOMAINS[@]}"
#
# If COVER_DOMAIN_TIER == "whitelist":
#   Builds the intersection of the passed domain list with WHITELIST_SAFE_DOMAINS
#   (sourced from lib/cover-domains.sh) and uses that restricted pool.
#   Falls back to the full pool if fewer than 2 whitelist-safe domains are in the pool.
# Otherwise:
#   Delegates directly to pick_reachable_cover_domain() using the full pool.

pick_reachable_cover_domain_tiered() {
  local current_domain="$1"
  local tier="$2"
  shift 2
  local full_pool=("$@")

  if [[ "$tier" == "whitelist" ]]; then
    # Require WHITELIST_SAFE_DOMAINS — caller must have sourced lib/cover-domains.sh.
    if [[ -z "${WHITELIST_SAFE_DOMAINS[*]+set}" ]]; then
      echo "[reality-cover] WHITELIST_SAFE_DOMAINS not loaded; falling back to full pool" >&2
    else
      local filtered=()
      local d w
      for d in "${full_pool[@]}"; do
        for w in "${WHITELIST_SAFE_DOMAINS[@]}"; do
          if [[ "$d" == "$w" ]]; then
            filtered+=("$d")
            break
          fi
        done
      done

      if (( ${#filtered[@]} >= 2 )); then
        pick_reachable_cover_domain "$current_domain" "${filtered[@]}"
        return
      fi

      echo "[reality-cover] whitelist pool has only ${#filtered[@]} domain(s) — using full pool" >&2
    fi
  fi

  # Default: full pool.
  pick_reachable_cover_domain "$current_domain" "${full_pool[@]}"
}
