#!/usr/bin/env bash
# lib/cover-domains.sh — shared cover-domain pool for VLESS/REALITY and MTProxy FakeTLS.
#
# Source this file; it populates the COVER_DOMAINS bash array.
# All entries serve TLS 1.3 on port 443 and are unsuspicious from Russian IPs.
#
# Usage:
#   source "${SCRIPT_DIR}/lib/cover-domains.sh"
#   # COVER_DOMAINS array is now available.

COVER_DOMAINS=(
  # ── International — verified accessible from Russian IPs ──────────────────
  "www.microsoft.com"
  "learn.microsoft.com"
  "www.office.com"
  "github.com"
  "www.bing.com"
  "www.apple.com"
  "www.samsung.com"
  "www.nvidia.com"
  "www.intel.com"
  "www.amd.com"
  "www.lenovo.com"
  "www.hp.com"
  "www.cisco.com"
  "www.jetbrains.com"
  "www.aliexpress.com"
  "www.amazon.com"
  "stackoverflow.com"
  "www.wikipedia.org"
  "store.steampowered.com"
  "www.twitch.tv"
  "www.cloudflare.com"
  # ── Russian domestic — high-traffic, unsuspicious from RU IPs ─────────────
  # Search / portals / social
  "www.yandex.ru"
  "mail.ru"
  "www.vk.com"
  "www.ok.ru"
  # E-commerce / retail
  "www.ozon.ru"
  "www.wildberries.ru"
  "www.avito.ru"
  "www.auto.ru"
  "www.sbermegamarket.ru"
  "www.lamoda.ru"
  "www.sportmaster.ru"
  "www.detmir.ru"
  "www.mvideo.ru"
  "www.eldorado.ru"
  "www.citilink.ru"
  "www.dns-shop.ru"
  "www.fix-price.ru"
  # Finance
  "www.sberbank.ru"
  "www.sber.ru"
  "www.tinkoff.ru"
  "www.vtb.ru"
  "www.alfabank.ru"
  "www.cbr.ru"
  # Telecom
  "www.beeline.ru"
  "www.mts.ru"
  "www.megafon.ru"
  "www.tele2.ru"
  "www.rostelecom.ru"
  # Government / public services
  "www.gosuslugi.ru"
  "www.nalog.gov.ru"
  "www.mos.ru"
  "www.kremlin.ru"
  "www.government.ru"
  "www.rosreestr.gov.ru"
  # Transport / logistics
  "www.rzd.ru"
  "www.aeroflot.ru"
  "www.s7.ru"
  "www.cdek.ru"
  "www.pochta.ru"
  # Media / news
  "www.rt.com"
  "www.rbc.ru"
  "www.ria.ru"
  "www.tass.ru"
  "www.interfax.ru"
  "www.kommersant.ru"
  "www.lenta.ru"
  # Tech / professional
  "habr.com"
  "www.kaspersky.ru"
  "www.1c.ru"
  "www.consultant.ru"
  # Entertainment / streaming
  "www.kinopoisk.ru"
  "www.ivi.ru"
  "www.rutube.ru"
  "www.okko.tv"
  "www.pikabu.ru"
  # Maps / jobs / energy
  "www.2gis.ru"
  "hh.ru"
  "www.gazprom.ru"
)

# WHITELIST_SAFE_DOMAINS — domestic-only subset.
#
# When COVER_DOMAIN_TIER=whitelist (set by operator or detected by check.sh),
# rotate-reality-cover.sh restricts cover domain rotation to this pool.
# Every entry here is a .ru government/bank/infrastructure service that remains
# reachable even under Russia's strictest ISP whitelist configurations.
#
# Invariant: all entries must also appear in COVER_DOMAINS above so that the
# full XRAY_COVER_DOMAINS pool always contains these as valid rotation targets.

WHITELIST_SAFE_DOMAINS=(
  # Government / state services
  "www.gosuslugi.ru"
  "lk.gosuslugi.ru"
  "www.nalog.gov.ru"
  "www.pfr.gov.ru"
  # Banking / finance (always whitelisted by regulation)
  "www.sberbank.ru"
  "online.sberbank.ru"
  "www.vtb.ru"
  "www.tinkoff.ru"
  "www.raiffeisen.ru"
  "www.cbr.ru"
  # Major domestic platforms
  "vk.com"
  "m.vk.com"
  "ok.ru"
  "www.yandex.ru"
  "mail.yandex.ru"
  "www.mail.ru"
  # Telecom operators (whitelisted by their own subscribers)
  "www.beeline.ru"
  "www.mts.ru"
  "www.megafon.ru"
  "www.tele2.ru"
  # Infrastructure / CDN used by Russian services
  "www.1c.ru"
  "habr.com"
)
