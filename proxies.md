# Active-Probing Resistant Proxies: A Technical Reference

## Executive Summary

Active probing is a two-phase censorship technique: censors first passively detect suspected proxy connections by traffic analysis, then actively send crafted packets to the server to confirm its nature. Most naive proxy implementations fail because they produce distinguishable responses to unexpected input, leak their protocol identity through TLS fingerprints, or are vulnerable to replay attacks. The current state-of-the-art defenses fall into five categories: (1) AEAD authentication with replay filtering, (2) "read-forever" / consistent error handling, (3) TLS camouflage with real browser fingerprints, (4) full TLS certificate cloning (REALITY), and (5) network-layer firewalls exploiting TTL asymmetry between users and GFW probers. This document covers each technique in depth and analyzes all protocols used in this repo (Xray/VLESS+REALITY, Shadowsocks, MTProxy/MTG+telemt, IKEv2, WireGuard) against that framework.

---

## 1. What Is Active Probing?

### 1.1 Two-Phase Detection

The Great Firewall of China (GFW) and similar censorship systems (Iran's IRGFW, Russia's TSPU) detect proxies in two phases[^1]:

1. **Passive detection** — Deep Packet Inspection (DPI) sniffs traffic for statistical signatures: packet size distributions, byte entropy, timing patterns, or explicit protocol headers.
2. **Active probing** — Once a server is suspected, the censor sends its own probe packets to the server to elicit a distinguishing response.

The passive step is the trigger; the active step is the confirming evidence. This means:
- A server can be suspected by passive detection but never blocked if it resists active probing
- A server that passes passive detection is still vulnerable if it leaks identity through active probing
- Active probing is necessary for block decisions in the Chinese model[^2]

### 1.2 Probe Taxonomy (GFW Observed)

Research by the GFW Report group (IMC'20 paper) identified five probe types sent to Shadowsocks servers[^1]:

| Type | Description | Share |
|------|-------------|-------|
| Exact replay | First data packets of a previously captured genuine connection | ~30% |
| Modified replay (byte 0 changed) | Replay with single-byte mutation | ~15% |
| Modified replay (bytes 0–7, 62–63) | Multi-byte mutation | ~15% |
| Random, 7–50 bytes | Unrelated random data | ~28% |
| Random, exactly 221 bytes | Fixed-length random probe | ~12% |

The GFW does not try all probe types simultaneously; it selects based on what it captured passively.

### 1.3 Operational Characteristics

From measurement experiments (July–November 2019)[^1]:

- **Scale**: 35,477 probes from **10,547 unique IP addresses**, all in China (AS4134 CHINANET, AS4837 CHINA169)
- **Central control**: Despite thousands of source IPs, TCP timestamp analysis reveals only **~9 physical systems** controlling all probes. The spoofed source IPs are a diversification strategy against IP-based blocking.
- **Trigger threshold**: As few as **13 genuine client connections** trigger probing
- **Replay delay**: Probes arrive within seconds of capture (minimum 0.4s), but can be held and replayed up to **400 hours later**
- **TTL of probes**: All probe packets have **TTL < 64** (Linux probing servers); legitimate Windows clients typically set TTL = 128[^2]
- **Persistence**: Probing continues as long as legitimate clients connect; stops when they stop

### 1.4 What Triggers the Passive Detector

For Shadowsocks specifically, the passive detector uses **packet size distributions** of the initial handshake[^1]. The Shadowsocks client sends a fixed-structure first packet (AEAD salt + encrypted SOCKS5 destination address) whose length is highly predictable. The [brdgrd](https://github.com/NullHypothesis/brdgrd) tool demonstrated that fragmenting this initial packet into smaller TCP segments effectively defeats passive detection.

For TLS-based proxies (Trojan, VLESS+TLS, V2Ray+WS+TLS), the passive detector was extended in October 2022 to fingerprint **TLS Client Hello** messages. Xray, V2Ray, and Trojan were blocked at scale; NaiveProxy was not — its Client Hello is indistinguishable from real Chrome/Firefox[^3].

---

## 2. Why Naive Proxies Fail

### 2.1 Unauthenticated Ciphers (Stream Ciphers)

Shadowsocks stream ciphers (RC4, chacha20 without Poly1305, AES-CFB) provide **confidentiality but not integrity**. The GFW exploits this:

1. Capture a legitimate ciphertext from a client connection
2. XOR a few bytes at known offsets to create a malleated ciphertext
3. Send the malleated ciphertext to the server
4. If the server decrypts and attempts to connect to the resulting (invalid) SOCKS5 address, it proves it's a Shadowsocks server
5. The server's response (TCP RST pattern, timeout, error code) is the confirming fingerprint[^4]

The BreakWa11 vulnerability (2015), the stream cipher oracle (2020 by Zhejiang Peng), and the partitioning oracle attacks (2021 by Len et al., USENIX Security) all stem from the same root cause: **lack of integrity protection**[^4].

### 2.2 Replay Vulnerability

Even with AEAD ciphers, a server that lacks replay filtering will respond identically to replayed legitimate traffic as to new traffic. The censor captures a valid AEAD ciphertext, replays it to the server, and compares the server's behavior to its response for fresh connections.

A replay filter based only on nonces (without timing) is insufficient: the GFW stores payloads for up to 400 hours before replaying them. Nonces would need to be remembered across server restarts forever — impractical. The correct defense requires **both nonce filtering and timestamp-based expiry**[^4]:

```
Accept if: HMAC(timestamp) valid AND timestamp is within ±N minutes of now AND nonce not seen
```

### 2.3 Inconsistent Error Handling

A proxy that immediately terminates (TCP RST or FIN) on receiving invalid input leaks:
1. **Connection teardown timing** — time from invalid data receipt to close
2. **TCP flags** — RST vs FIN carries different meanings
3. **Unique timeout values** — each implementation uses different timeouts

Frolov et al. demonstrated that Shadowsocks-python and OutlineVPN could be fingerprinted purely from TCP teardown behavior after the server closed an invalid connection[^4]. The fix: **"read forever"** — on protocol error, the server should drain input silently and never actively close, letting the remote side time out or close first.

### 2.4 TLS Fingerprint Leakage

Even a proxy wrapped in standard TLS can be identified if its **TLS Client Hello** differs from a real browser. Each TLS implementation produces a characteristic ClientHello with specific cipher suite ordering, extension set, and extension field values. The GFW maintains a whitelist of known-legitimate fingerprints (Chrome, Firefox, Safari, curl) and flags anomalous ones.

In October 2022, Trojan, VLESS, V2Ray TLS+WebSocket, and gRPC-based proxies were blocked at scale in China. NaiveProxy (which uses Chromium's network stack) was not. The hypothesis: GFW was using TLS fingerprinting to distinguish proxy clients from real browsers[^3].

### 2.5 TLS-in-TLS Fingerprinting

When proxy protocols layer their own TLS inside another TLS connection (e.g., VLESS+TLS inside Nginx TLS), the inner TLS session produces distinctive packet size and timing patterns. Machine learning classifiers on network flow statistics can detect the characteristic entropy of encrypted-over-encrypted data[^5]. This is distinct from Client Hello fingerprinting — it operates on traffic flows, not handshakes.

---

## 3. Defense Taxonomy

### 3.1 Class A: AEAD + Replay Filtering (Shadowsocks)

**Principle**: Authenticate every byte; reject replayed packets using timestamp + nonce.

**Required configuration for resistance**:
1. Use AEAD ciphers: `chacha20-ietf-poly1305`, `aes-256-gcm`, `aes-128-gcm`[^4]
2. Use a long random password: `openssl rand -base64 16`
3. Deploy a replay filter with both nonce storage and timestamp checking
4. Disable UDP (UDP has weaker replay protection)
5. Implement "read forever" on invalid input

**Remaining risk**: Passive traffic analysis can still identify the characteristic AEAD salt + length structure of the Shadowsocks AEAD header. Partitioning oracle attacks require weak passwords; mitigated by enforcing strong passwords at the server.

**Assessment for this repo**: Xray's Shadowsocks implementation uses `2022-blake3-aes-256-gcm` (SIP022) which includes a fixed session subkey derivation and built-in replay window. Stronger than classic Shadowsocks AEAD.

---

### 3.2 Class B: Pluggable Transports (obfs4, meek)

**Principle**: Encode proxy traffic into a format indistinguishable from an allowed protocol or randomize it to be unclassifiable.

**obfs4** (used by Tor): Applies a Curve25519 + Elligator2-based handshake followed by a high-entropy stream. The key property is *flow uniformity*: obfs4 traffic looks like uniformly random bytes, not any recognized protocol. The server is identified by a public key embedded in a "bridge line", not by its IP/port. Active probing is resisted because without the server's public key, an adversary cannot complete the obfs4 handshake; any probe that doesn't know the key is silently dropped (constant-time rejection).

**meek**: Tunnels through CDN (Cloudflare, Azure, AWS) using standard HTTPS. Censors cannot block the CDN IP without blocking all traffic to that CDN. High latency; high cost per byte. Not suitable for high-bandwidth VPN use.

**v2ray-plugin** (WebSocket+TLS): Wraps SS/VLESS in a WebSocket handshake inside TLS. Looks like HTTPS. Requires a real domain + certificate. Vulnerable to TLS fingerprinting (addressed by uTLS).

---

### 3.3 Class C: TLS Camouflage (Trojan, NaiveProxy)

**Principle**: Run the proxy service behind real TLS using a real domain and certificate. All unrecognized connections are forwarded to a backend HTTPS server, so active probes get a legitimate HTTPS response.

**Trojan protocol**[^6]:
```
[TLS] → SHA224(password) (56 bytes) + CRLF + SOCKS5 request
```
On TLS handshake, any client that doesn't send the correct password hash gets proxied to a real web server. The GFW's active probe sees a real HTTPS response. To distinguish Trojan from real HTTPS, the censor would need to know the password.

**Resistance profile**:
- ✅ Active probing: fallback to real web server gives authentic HTTPS response
- ⚠️ TLS fingerprinting: standard Go TLS → detectable Client Hello (fixed by uTLS/Trojan-Go)
- ⚠️ TLS-in-TLS: inner proxy layer can be statistically distinguished from real HTTPS (see Class D)

**NaiveProxy**: Uses Chromium's actual network stack for TLS, making Client Hello byte-for-byte identical to Chrome. Was the only TLS-based proxy not mass-blocked in October 2022[^3].

---

### 3.4 Class D: Certificate Cloning — REALITY

**Principle**: The server presents an **ephemeral TLS certificate** that appears valid for a real target domain, authenticated by a shared Curve25519 key rather than a certificate authority. Non-REALITY connections are forwarded to the real target server, returning its actual responses — making the server appear to be a transparent port-forward of the target.

**How REALITY works**[^7]:

1. **Setup**: Server operator chooses a `target` (e.g., `www.cloudflare.com:443`) and generates an X25519 keypair. The public key is distributed to clients.

2. **Client handshake**: Client uses uTLS to construct a Chrome/Firefox-fingerprinted ClientHello. It encodes authentication data in the **Session ID field** of the ClientHello:
   ```
   SessionId[0:4]   = xray version
   SessionId[4:8]   = current Unix timestamp
   SessionId[8:16]  = shortId (identifies client group)
   SessionId[16:32] = AEAD(AuthKey, SessionId[0:16], ClientHello_raw)
   ```
   where `AuthKey = HKDF(SHA256, ECDHE_shared_secret, ClientHello.Random[0:20], "REALITY")`[^8]

3. **Server validation**: Server uses its private key to compute the same ECDHE shared secret and AuthKey. It verifies the AEAD-encrypted Session ID. If verification fails, the connection is silently forwarded to the real target.

4. **Ephemeral certificate**: Server issues an ed25519 certificate signed as:
   ```
   cert.Signature = HMAC-SHA512(AuthKey, cert.PublicKey)
   ```
   Client verifies this HMAC. If it matches → real REALITY session. If it doesn't but the cert is CA-valid for the SNI → client received real target cert (potential MITM or GFW redirect) → enters spider mode.

5. **Spider mode**: If the client detects it received the real target's cert (not the REALITY ephemeral cert), it spawns goroutines to browse the target website realistically (fetching pages, following links, adding cookies) to cover its tracks before returning an error[^8].

**Anti-quantum option**: ML-DSA-65 (CRYSTALS-Dilithium level 3) signatures can be added to the cert extensions for post-quantum authentication of the ephemeral certificate[^8].

**Resistance profile**:
- ✅ Active probing: non-REALITY probe gets real target server's response
- ✅ TLS Client Hello fingerprint: uTLS mimics real browser exactly
- ✅ TLS-in-TLS: XTLS Vision extension sends inner TLS data in the outer TLS record layer directly (no tunnel header overhead)
- ✅ Certificate chain attacks: attacker cannot forge the ephemeral cert without the server's X25519 private key
- ✅ Replay: Session ID timestamp embedded in ClientHello; server can enforce `maxTimeDiff`
- ⚠️ Target website leaks: sharing a REALITY server with others who use it as an SNI proxy for VLESS+WS can lead to the VLESS+WS traffic being detected on the REALITY server's IP[^9]
- ⚠️ Target selection: target must support TLS 1.3 + H2; choosing a very popular target (cloudflare.com) makes collateral blocking expensive but also makes the server less unique

---

### 3.5 Class E: QUIC Camouflage (Hysteria2, TUIC)

**Principle**: Run over QUIC (UDP), masquerade as HTTP/3. Blocking requires the censor to block all UDP traffic to port 443 or all QUIC — causing massive collateral damage.

**Hysteria2**[^10]:
- Customized QUIC with congestion control tuned for lossy/restricted networks (BBR variant)
- Traffic appears as standard HTTP/3 (QUIC + TLS 1.3 with h3 ALPN)
- Active probing resistance: non-Hysteria QUIC clients get a valid HTTP/3 response
- Weakness: Iran blocks most UDP → Hysteria unusable[^11]; China has begun QUIC throttling

**TUIC v5**: Similar QUIC-over-TLS approach, supports multiplexing over a single QUIC connection.

---

### 3.6 Class F: Network-Layer Firewall (TTL Asymmetry)

**Principle**: GFW probe servers are Linux machines in China; their IP-spoofed probes have TTL ≤ 64. Legitimate users from outside China with Windows/macOS have TTL = 128 when leaving their machine, and enough hops that TTL > 64 when reaching the server.

**obfs4 active probe resistance**: When an obfs4 server receives bytes that don't match a valid Elligator2-encoded Curve25519 key share, it reads a random amount of data and closes silently. A random active probe sees a silent close — indistinguishable from a port-stealth firewall rule or closed port. Anti-replay is intrinsic: each handshake uses a fresh ephemeral keypair; capturing and replaying a legitimate handshake fails the ECDH verification.

**iptables rules**[^2]:
```bash
iptables -A INPUT -m ttl --ttl-gt 80 -j ACCEPT    # accept legit users (TTL > 80)
iptables -A INPUT -p icmp -j ACCEPT                 # allow pings
iptables -A INPUT -p tcp --dport 22 -j ACCEPT       # allow SSH
iptables -A INPUT -i lo -j ACCEPT                   # loopback
iptables -A INPUT -m state --state RELATED,ESTABLISHED -j ACCEPT
iptables -A INPUT -s 1.2.3.4 -j ACCEPT             # explicit whitelist
iptables -P INPUT DROP
```

**Experimental results**[^2]: 18-day experiment with SSR + MTProto servers:
- Servers **without** firewall: blocked within minutes to 1 hour
- Servers **with** TTL firewall: survived entire 18-day experiment without blocking

**Caveats**:
- Linux clients from nearby ASes may arrive with TTL ≤ 80; threshold may need tuning
- This is an operational defense, not a protocol-level defense — it doesn't make the protocol undetectable, it just prevents the prober from confirming it
- Effective for all protocols equally (tested: SS, SSR, MTProto)[^2]

---

## 4. Protocol-by-Protocol Analysis

### 4.1 VLESS + REALITY (Xray) — This Repo's Primary Protocol

**Active probing resistance**: ✅ Excellent  
**TLS fingerprint resistance**: ✅ Excellent (uTLS)  
**Replay resistance**: ✅ ECDHE auth + timestamp in SessionId  

REALITY is the current gold standard for active-probing resistance in the Xray ecosystem. The key insight is that the server is genuinely a port-forward of the target — not merely claiming to be. The ephemeral certificate verification is cryptographically unforgeable without the server's private key.

**Config best practices** for this repo:
```json5
"realitySettings": {
    "target": "www.cloudflare.com:443",  // TLSv1.3 + H2 + non-redirecting
    "serverNames": ["www.cloudflare.com"],
    "privateKey": "<generated>",
    "shortIds": ["<random>"],
    "maxTimeDiff": 60000,               // 60s clock drift tolerance
    "show": false                        // never log auth keys
}
```

**Residual risks**:
- `show: true` logs authentication keys to stdout
- Choosing a target IP geographically close to the server improves plausibility (lower latency anomaly)
- Probing with `spiderX` is essential so that clients receiving real certs browse naturally

---

### 4.2 Shadowsocks AEAD (Xray, port 8388)

**Active probing resistance**: ⚠️ Moderate (depends on configuration)  
**Replay resistance**: ⚠️ Requires anti-replay window enabled  
**Passive detection**: ⚠️ Characteristic first-packet structure detectable  

Shadowsocks AEAD stops malleability-based active probing (stream cipher oracle attacks). But the initial AEAD salt (16–32 random bytes) + length ciphertext has a fixed structure detectable by passive DPI. The SIP022 variant (`2022-blake3-aes-256-gcm`) improves this by using session subkeys.

**Requirements** for resistance:
1. AEAD cipher mandatory (`2022-blake3-aes-256-gcm` preferred)
2. Long random password (>128-bit entropy)
3. Anti-replay window enabled in Xray config
4. "read forever" behavior on invalid input (verify Xray's behavior)
5. UDP disabled if replay-window is not persistent across restarts

---

### 4.3 MTProxy / MTG (port 2083)

**Active probing resistance**: ✅ Good (FakeTLS + domain fronting)  
**TLS fingerprint resistance**: ✅ Good (mimics TLS statistical characteristics)  

MTG's two key mechanisms[^12]:

**Domain fronting**: On any rejected connection (anti-replay failure, invalid secret, accidental probe), MTG does not close the connection. It opens a connection to the configured cover domain and **proxies the original bytes byte-for-byte** to that domain, returning the response unmodified. An active probe receives an authentic response from, e.g., `www.cloudflare.com`.

**Doppelganger**: Even for accepted connections, MTG emulates the traffic timing and chunk patterns of the cover domain's typical application behavior, making flow statistics indistinguishable from legitimate traffic to that domain.

**MTProxy secret format**: `ee<32-hex-key><hex-domain>` — the `ee` prefix indicates FakeTLS mode. The domain hex is the cover domain. Rotation only changes which domain is "primary" in the credentials display; all `tls_domains` in the config are always served.

**Residual risk**: MTProxy protocol is well-known; fingerprinting of the inner MTProto stream is possible if FakeTLS is stripped. The TTL firewall is a recommended addition.

---

### 4.4 MTProxy / telemt (port 2083, alternative backend)

**Active probing resistance**: ✅ Good (same FakeTLS mechanism)  
**Config correctness concern**: API whitelist bug (fixed in this repo)  

telemt uses the same FakeTLS cover domain mechanism as MTG. Key differences:
- Rust implementation, lower memory footprint
- Supports a pool of `tls_domains` (35 domains) for domain rotation without restart
- Config separates raw key (`[access.users]`) from TLS cover domain (`[censorship]`)

Fixed vulnerabilities in this repo:
1. `[server.api] whitelist` must include `172.16.0.0/12` — Docker NAT rewrites host source IP to bridge gateway
2. `[general.links] show = "none"` — prevents `ee<key><domain>` leakage to container logs

---

### 4.5 IKEv2/IPsec (strongSwan)

**Active probing resistance**: ⚠️ Poor  
**Passive detection**: ⚠️ Highly detectable  

IKEv2 uses UDP/500 or UDP/4500 with a well-defined protocol structure (IKE_SA_INIT includes clear-text proposal payloads). The protocol is trivially identifiable passively. Active probing: send an IKE_SA_INIT; if the server responds with IKE_SA_INIT_RESPONSE, it's confirmed.

No camouflage mechanism exists for standard IKEv2. It relies on IPs not being enumerated passively. In high-censorship environments (Iran, China), IKEv2 is commonly blocked.

**Recommendation**: Use IKEv2 only on networks where it hasn't been specifically blocked (e.g., corporate VPNs, lower-censorship environments). Do not rely on it as primary circumvention in CN/IR.

---

### 4.6 WireGuard (UDP)

**Active probing resistance**: ⚠️ Moderate (by design, but detectable)  
**Passive detection**: ⚠️ Detectable by UDP handshake structure  

WireGuard's handshake initiation packet is 148 bytes of (mostly) random data, but the first 4 bytes are `0x01 0x00 0x00 0x00` (message type = initiation). Passive detection is possible via this header.

For active probing: send a WireGuard initiation to a non-WireGuard endpoint → no response. Send to a WireGuard endpoint → Handshake Response (92 bytes) or silence (if the initiator MAC is invalid). The MAC validation means random probes are dropped silently — which is a good property.

However, WireGuard has no obfuscation layer. In Iran, UDP is broadly rate-limited or blocked[^11], making WireGuard unreliable. In China, WireGuard on UDP/51820 is identifiable by passive DPI.

**AmneziaWG**: A WireGuard fork that randomizes the first 4 bytes of each message type using a configurable junk padding scheme, making passive fingerprinting harder.

**Recommendation**: Consider AmneziaWG or wrapping WireGuard in a WireGuard-over-TCP/TLS layer (e.g., wstunnel) for high-censorship environments.

---

## 5. Comparison Matrix

| Protocol | Passive DPI | Active Probe | TLS Fingerprint | Replay | UDP Blocked |
|----------|-------------|--------------|-----------------|--------|-------------|
| VLESS + REALITY | ✅ | ✅ | ✅ | ✅ | N/A (TCP) |
| Trojan + uTLS | ✅ | ✅ | ✅ | ✅ | N/A |
| Shadowsocks AEAD | ⚠️ | ✅ (if anti-replay) | N/A | ⚠️ | N/A |
| MTProxy FakeTLS | ✅ | ✅ | ✅ | ✅ | N/A |
| NaiveProxy | ✅ | ✅ | ✅ | ✅ | N/A |
| Hysteria2 (QUIC) | ✅ | ✅ | ✅ | ✅ | ❌ |
| obfs4 | ✅ | ✅ | N/A | ✅ | N/A |
| WireGuard | ❌ | ⚠️ | N/A | N/A | ❌ |
| IKEv2 | ❌ | ❌ | N/A | N/A | ❌ |

Legend: ✅ = resistant, ⚠️ = partial/conditional, ❌ = not resistant

---

## 6. Remaining Attack Surfaces

Even with the strongest protocol-level defenses, several attack vectors remain:

### 6.1 Traffic Correlation (Timing Analysis)
An adversary with visibility on both sides of the connection (ingress at client, egress at VPS) can correlate encrypted streams by timing. This requires global passive observation and is generally not deployed against individual users at scale — only targeted surveillance.

### 6.2 IP Reputation / ASN Blocking
VPS providers (Bandwagonhost, DigitalOcean, Vultr) have ASN ranges that censors block broadly when circumvention activity is high. This is the "blunt instrument" fallback when active probing fails. Residential IPs or less-known datacenter ranges have longer survival times.

### 6.3 Certificate Transparency / Domain Intelligence
REALITY servers must choose a target domain. If the operator chooses an unusual combination of target domain + server IP (e.g., server in Malaysia pointing at `dl.google.com`), passive traffic analysis may flag the anomaly. Choosing a target with geographically plausible CDN/IP proximity reduces this risk.

### 6.4 Protocol Stacking Leaks
REALITY with protocols other than XTLS-rprx-vision (e.g., VMess-over-REALITY, VLESS+WebSocket+REALITY) reintroduce TLS-in-TLS patterns detectable by flow analysis[^7]. Only `xtls-rprx-vision` splices the inner TLS record layer into the outer REALITY connection cleanly.

### 6.5 REALITY Abuse as SNI Proxy
If a REALITY server's target domain is fronting CDN traffic, other users may exploit the REALITY server as a CDN proxy by sending non-REALITY traffic that gets forwarded to the CDN. If those forwarded sessions carry detectable proxy protocols (VLESS+WS), the REALITY server's IP gets flagged through secondary detection[^9].

### 6.6 Partitioning Oracle (Shadowsocks)
Len et al. (USENIX Security 2021): using a Shadowsocks server as a decryption oracle over multiple sessions, an attacker can recover weak passwords in O(password_space / n_blocks) queries. Mitigated by strong random passwords.

### 6.7 REALITY Rate-Limit Timing Oracle

REALITY's optional `limitFallbackUpload` / `limitFallbackDownload` parameters, if set to non-zero non-randomized values, create a **timing fingerprint**: an active probe that fails ECDH auth gets rate-limited at a characteristic bandwidth; a real client does not. The REALITY README explicitly warns: *"It's a detectable pattern, not recommended to be enabled; RANDOMIZE these parameters if you're a web-panel/one-click-script developer."*[^7]

Leave both at `0` (disabled) unless you have a specific need — and if enabling, randomize `bytesPerSec` per-client.

---

## 7. Recommendations for hogen-vpn

### 7.1 Immediate (already implemented)
- ✅ VLESS + REALITY on port 443 — best possible active-probing resistance
- ✅ Shadowsocks `aes-256-gcm` via Xray — adequate for non-CN environments
- ✅ MTProxy FakeTLS with cover domain rotation — good for Telegram access

### 7.2 Operational Hardening (recommended additions)

**Add TTL firewall on the host** for any Shadowsocks or MTProxy ports:
```bash
# Drop GFW probe traffic (TTL < 64 from Linux probers)
iptables -I INPUT -p tcp -m multiport --dports 2083,8388,8443 -m ttl --ttl-lt 65 -j DROP
```
This is protocol-agnostic and adds a defense layer for all non-REALITY protocols[^2].

**REALITY target selection guidelines**:
1. Choose a target domain with TLS 1.3 + H2 + no redirect (e.g., `dl.google.com`)
2. Choose a target whose CDN/origin IP is geographically near your server
3. Prefer targets where "Server Hello and subsequent handshake messages are encrypted together" (reduces handshake fingerprinting)
4. Avoid highly popular shared CDN frontends that make the server a high-value abuse target[^9]

**Shadowsocks anti-replay**: Verify Xray's `inbound.streamSettings.security` includes the anti-replay window. Consider switching to `2022-blake3-aes-256-gcm` for stronger session binding.

**WireGuard**: For use in high-censorship environments, consider one of:
1. **AmneziaWG** — WireGuard fork that randomizes handshake header magic bytes and inserts junk packets; drop-in replacement
2. **udp2raw** — wraps WireGuard UDP in TCP with optional FEC for lossy networks
3. **WireGuard-over-TCP behind REALITY** — run WireGuard-TCP as a VLESS fallback inside a REALITY inbound

As-is, WireGuard is fingerprintable and UDP may be blocked.

**IKEv2**: Do not rely on IKEv2 as the primary circumvention protocol. Offer it as a convenience for users in lower-censorship environments. Add a note in user documentation.

### 7.3 Protocol Priority for High-Censorship Environments

```
VLESS+REALITY > MTProxy FakeTLS > Shadowsocks 2022-AEAD > Trojan+uTLS > WireGuard (TCP wrapper) > IKEv2 (non-CN/IR only)
```

### 7.3 IP Hygiene and Operational Security

- Rotate server IPs monthly or after any suspected detection event
- Avoid ASNs pre-blocked in target countries: Vultr, DigitalOcean, Linode ASNs are commonly enumerated in Iran/China
- `fail2ban` is already in this stack — extend it to watch for repeated connections that complete the TLS ClientHello then immediately close (classic active probe signature for Trojan/VLESS)
- Run each protocol on non-standard ports when possible (avoid the well-known SS port 8388 in high-censorship environments)

---

## Key Repositories

| Repository | Purpose | Key References |
|------------|---------|----------------|
| [XTLS/REALITY](https://github.com/XTLS/REALITY) | REALITY protocol spec + server implementation | README.md |
| [XTLS/Xray-core](https://github.com/XTLS/Xray-core) | Xray proxy core (VLESS, REALITY, SS) | `transport/internet/reality/reality.go` |
| [net4people/bbs](https://github.com/net4people/bbs) | Censorship circumvention research forum | Issues #22, #58, #129, #246 |
| [9seconds/mtg](https://github.com/9seconds/mtg) | MTG MTProxy implementation | README.md |
| [p4gefau1t/trojan-go](https://github.com/p4gefau1t/trojan-go) | Trojan-Go with uTLS + WS support | README.md |
| [apernet/hysteria](https://github.com/apernet/hysteria) | Hysteria2 QUIC-based proxy | README.md |
| [refraction-networking/utls](https://github.com/refraction-networking/utls) | TLS fingerprint impersonation library | Used by Xray, Trojan-Go, NaiveProxy |

---

## Confidence Assessment

| Claim | Confidence | Basis |
|-------|-----------|-------|
| GFW active probing mechanics | High | Peer-reviewed IMC'20 paper, empirical experiments |
| REALITY handshake implementation | High | Source code (`reality.go`) reviewed directly |
| TLS Client Hello fingerprinting causing Oct 2022 blocks | Medium-High | GFW Report analysis; NaiveProxy exception is strong evidence |
| TTL firewall survival results | Medium | Single 18-day experiment, no independent replication |
| MTG doppelganger mechanism | High | Source README, implementation description |
| Iran UDP blocking | High | Consistent user reports across net4people/bbs |
| REALITY SNI proxy abuse vector | Medium | Single reported incident, mechanism plausible |

---

## Footnotes

[^1]: GFW Report, "How China Detects and Blocks Shadowsocks" (Dec 2019), [net4people/bbs #22](https://github.com/net4people/bbs/issues/22). IMC'20 paper: https://gfw.report/publications/imc20/data/paper/shadowsocks.pdf

[^2]: UjuiUjuMandan, "An Eye for an Eye: Countering GFW Active Probing with a Whitelist Firewall" (Apr 2023), [net4people/bbs #246](https://github.com/net4people/bbs/issues/246)

[^3]: GFW Report, "Large scale blocking of TLS-based censorship circumvention tools in China" (Oct 2022), [net4people/bbs #129](https://github.com/net4people/bbs/issues/129)

[^4]: GFW Report, David Fifield, Amir Houmansadr, "A practical guide to defend against the GFW's latest active probing" (Jan 2021), [net4people/bbs #58](https://github.com/net4people/bbs/issues/58). Full paper: https://gfw.report/blog/ss_advise/en/

[^5]: mmmray, "Looking for: A good paper on how TLS-in-TLS detection works?" (Aug 2023), [net4people/bbs #281](https://github.com/net4people/bbs/issues/281). References Xray-core discussion #1295 on ML-based TLS-in-TLS detection.

[^6]: p4gefau1t/trojan-go README, [GitHub](https://github.com/p4gefau1t/trojan-go/blob/master/README.md). Features: TLS tunnel, fallback to real web server, TLS fingerprint spoofing via uTLS.

[^7]: XTLS/REALITY README, [GitHub](https://github.com/XTLS/REALITY/blob/main/README.md). Notes: "不建议" (not recommended) to use REALITY with protocols other than XTLS due to TLS-in-TLS characteristics.

[^8]: XTLS/Xray-core, `transport/internet/reality/reality.go`, [GitHub](https://github.com/XTLS/Xray-core/blob/main/transport/internet/reality/reality.go). Key functions: `UClient()` (client auth encoding), `VerifyPeerCertificate()` (ephemeral cert verification), spider mode (lines ~120–180).

[^9]: mmmray, "REALITY servers in Iran being abused as sort-of SNI proxies" (May 2024), [net4people/bbs #359](https://github.com/net4people/bbs/issues/359)

[^10]: apernet/hysteria README, [GitHub](https://github.com/apernet/hysteria/blob/master/README.md). "The protocol masquerades as standard HTTP/3 traffic."

[^11]: poorp, "A summary on Iran's current internet situation" (Dec 2022), [net4people/bbs #182](https://github.com/net4people/bbs/issues/182). UDP blocked; WireGuard, Hysteria, OpenVPN UDP non-functional.

[^12]: 9seconds/mtg README, [GitHub](https://github.com/9seconds/mtg/blob/master/README.md). Domain fronting and doppelganger mechanisms described under "Rationale".
