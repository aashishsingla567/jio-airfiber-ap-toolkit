# End-to-End Network Optimization Playbook

This guide documents the complete **network-level optimization playbook** for a dual-device Reliance Jio setup:

- **Main Router (Gateway):** JioFiber / Jio Centrum Home Gateway (`JCOW404`, TeamF1 `/platform.cgi`) at `192.168.1.1`
- **Secondary Dumb AP:** Repurposed Jio AirFiber IDU (`JIDU6111`, JioWRT `/WCGI`) at `192.168.1.250` (LAN-to-LAN, DHCP off, WAN empty)

Everything here is fixed **at the network layer** so every client (laptops, phones, TVs) benefits automatically without per-machine hacks.

---

## Reference Topology & Allocation Plan

```text
[Jio GPON Fiber]
        │
        ▼
[Main Router — Jio Centrum JCOW404 (192.168.1.1)]
  • DHCP Pool:     192.168.1.30 – 192.168.1.240 (24h lease)
  • DHCP DNS:      IPv4 1.1.1.1 / 1.0.0.1 + IPv6 2606:4700:4700::1111 / ::1001 (domain: home.arpa)
  • Firewall:      Block outbound QUIC (UDP:443) on IPv4 & IPv6 → clean TCP:443
  • 5 GHz Radio:   Plume Auto (e.g. UNII-1 Ch 44/80 or UNII-3 Ch 157/80)
  • 2.4 GHz Radio: Plume Auto → Ch 6   (20 MHz)
        │
        │  Gigabit Ethernet (Main LAN → AP LAN; AP WAN stays EMPTY)
        ▼
[Dumb AP — Jio AirFiber JIDU6111 (192.168.1.250)]
  • Static LAN IP: 192.168.1.250 (outside DHCP pool & low static gear)
  • IPv4 DHCP:     OFF (dhcpMode="1")
  • MLD / IGMP:    OFF (mldStatus=false)
  • 5 GHz Radio:   Opposite clean non-DFS 80 MHz block (e.g. UNII-3 Ch 149/80 when Main + neighbors are on UNII-1)
  • 2.4 GHz Radio: Ch 1  (20 MHz — non-overlapping with Main Ch 6)
        │
        ▼
[Phones / Laptops / TVs / Static Gear (.2–.29 reserved for NVRs/cameras)]
```

### IP Address Allocation Table

| Range | Purpose |
|---|---|
| `192.168.1.1` | Main router (`JCOW404`) |
| `192.168.1.2 – .29` | Reserved for static LAN devices (NVRs, IP cameras, NAS, switches) |
| `192.168.1.30 – .240` | Main router DHCP pool (24h lease) |
| `192.168.1.241 – .254` | Reserved for static APs (`.250` = dumb `JIDU6111` AP) |

### Non-Overlapping Wi-Fi Channel Plan (India / `IN`)

| Band | Main Router (`192.168.1.1`, Plume-managed) | Dumb AP (`192.168.1.250`, no WAN) | Why |
|---|---|---|---|
| **5 GHz** | Plume Auto (e.g. **Ch 44** UNII-1 or **Ch 157** UNII-3, `80 MHz`) | **Opposite clean non-DFS block**: **Ch 149** (`80 MHz`, covers 149–161) if Main/neighbors occupy UNII-1 (`36–48`), or **Ch 36** (`80 MHz`) if Main occupies UNII-3 | Both UNII-1 (`36–48`) and UNII-3 (`149–161`) are **non-DFS** in `IN`, zero overlap, avoids DFS Ch 100 radar pauses |
| **2.4 GHz** | **Ch 6** (`20 MHz`) | **Ch 1** (`20 MHz`) | Non-overlapping 20 MHz blocks; avoids 40 MHz co-channel splatter |

> **Verified Plume quirk (`JCOW404`):** `JCOW404` builds with `tf1_hidden_plumeRadio=1` reset `192.168.1.1`'s channels back to `Auto` and can dynamically hop 5 GHz between UNII-3 (`157/80`) and UNII-1 (`44/80`). Because the dumb `JIDU6111` AP has no WAN access, Plume can **never** touch it — always inspect both `./jio-centrum.sh status` AND local neighbor 5 GHz occupancy (`system_profiler SPAirPortDataType` on macOS), then lock `192.168.1.250` to the cleaner opposite non-DFS 80 MHz block (e.g. `Ch 149/80MHz` + `Ch 1/20MHz`).

---

## Diagnosed Root Causes & Network-Level Fixes

These are real failure modes measured on a 100 Mbps symmetrical JioFiber line where 1080p YouTube still buffered despite 85–104 Mbps raw throughput and 0% WAN packet loss:

### 1. Jio IPv6 YouTube GGC Cache-Miss Collapse + Unstoppable Dumb-AP IPv6 RAs

- **Symptom:** Viral/popular videos stream at 70–95 Mbps, while niche/recent videos (< 5k views) buffer indefinitely on 1080p across browsers, phones, and TVs.
- **Root cause (two bugs stacking):**
  1. On Jio IPv6 (`2405:201::/32`), YouTube assigns uncached/cold videos to Jio GGC nodes (e.g. `sn-gwpa-pmjk` or IPv6-only `sn-gwpa-pmje7`) that crawl at **0.7–0.85 Mbps** or **time out completely**, while the exact same videos pull **23–83 Mbps over IPv4**.
  2. The dumb `JIDU6111` AP (`R2.0.18.2`) blocks `setRadvdConfiguration`, `setLanIpv6Configuration`, and `setIpMode` with HTTP 400, so it keeps broadcasting `pref=high` link-local IPv6 Router Advertisements (2h lifetime) with an empty WAN alongside the real main router (1h lifetime).
- **Network-level fix (and firmware limit):**
  - On non-GPON routers (or a downstream OpenWrt/GL.iNet router), disable LAN IPv6 / `radvd` so clients use clean IPv4 and the dumb AP's link-local RA becomes inert.
  - **Verified `JCOW404` GPON quirk:** Even after rebooting with `IPv6Enable=0`, Jio's GPON/TR-069 stack on `SRCMTF1_JCOW404_R3.19.3` still re-advertises the ISP `/64` prefix and locks out `firewallRulesIPv6.html`. Therefore on stock `JCOW404`, keep `IPv6Enable=1`, block QUIC UDP:443 on **both** IPv4 (`firewallRules.html`) and IPv6 (`firewallRulesIPv6.html`, `Direction=Outbound`) via `./jio-centrum.sh block-quic`, and if a specific workstation still hits Jio's IPv6 GGC nodes, either place an OpenWrt router behind `192.168.1.1` or set that client's Wi-Fi IPv6 to Link-Local Only (`sudo networksetup -setv6linklocal Wi-Fi` on macOS).

### 2. QUIC (HTTP/3 UDP:443) Stalls on Jio

- **Symptom:** Browsers and YouTube apps experience periodic playback stalls and latency spikes (> 100 ms on IPv6 UDP:443 bursts) even when TCP throughput to the exact same GGC host is 80–90 Mbps.
- **Network-level fix:** Block outbound `UDP:443` on the main router (`./jio-centrum.sh block-quic`). All browsers, phones, and smart TVs automatically fall back to clean HTTP/2 over `TCP:443` within milliseconds.

### 3. Static AP IPv4 Collision (`.2` Trap)

- **Symptom:** Management UI at `https://192.168.1.2` fails or opens an NVR/camera login page instead of the Jio AP; ARP churn on the LAN.
- **Root cause:** Default `192.168.1.2` often overlaps with the main router's DHCP pool (`192.168.1.2–.254`) or static CCTV/NVR gear.
- **Network-level fix:**
  1. On the AP: run `./jio-wcgi.sh find-free-ip` and move the AP to a high static IP like `192.168.1.250` (conflict-checked automatically by `set-lan-ip`).
  2. On the main router: restrict DHCP to `192.168.1.30 – 192.168.1.240` (`./jio-centrum.sh set-lan-dhcp`).
  3. **Recovery trick:** If an IPv4 collision ever hides the Jio AP, reach it over its IPv6 link-local address (`ndp -rn` on macOS) via `JIO_URL='https://[fe80::...%25en0]/WCGI'`.

### 4. Wi-Fi Co-Channel Overlap & DFS Ch 100 Radar Channels

- **Symptom:** High Wi-Fi TX error counts (thousands of errors over a day) and jitter spikes (6–16 ms to local AP) despite strong RSSI (`-56 dBm`).
- **Root cause:** Both Jio routers default to `Auto` channel, frequently landing on the same 80 MHz DFS Channel 100 block (and 40 MHz on 2.4 GHz).
- **Network-level fix:** Lock explicit non-DFS, non-overlapping channels on both boxes (`./jio-wcgi.sh set-wifi-channel` + `./jio-centrum.sh set-wifi`). In live testing this improved SNR from 34 → 39 dB, cut AP jitter 9× (6.5 ms → 0.71 ms), and dropped ongoing 5 GHz TX errors to **0**.

### 5. Direct Fast Dual-Stack DNS & Clean Search Domain via DHCP / DHCPv6

- **Root cause:** Stock `JCOW404` defaults to `DNS Proxy` (`1`) on both `lanIPv4Config.html` and `lanIPv6Config.html` (forwarding queries to Jio ISP DNS) and ships `DomainName=www.google.com` on `lanIPv6Config.html` (injecting `search domain: www.google.com` onto LAN clients).
- **Fix:**
  1. IPv4 DHCP: hand out `1.1.1.1` / `1.0.0.1` directly (`./jio-centrum.sh set-lan-dhcp`, `CENTRUM_DNS_MODE=3`).
  2. IPv6 LAN: hand out `2606:4700:4700::1111` / `2606:4700:4700::1001` directly and set `DomainName=home.arpa` (`./jio-centrum.sh set-lan-ipv6`, included in `optimize-all`).
  3. **Post-reboot note:** On `JCOW404` reboot, TR-069/boot resets IPv4 DHCP DNS back to `DNS Proxy` (1h lease) while preserving the `.30–.240` pool and QUIC firewall rules — re-run `./jio-centrum.sh set-lan-dhcp` after any main-router reboot.

---

## Measured Before vs. After (1080p YouTube, Default OS Stack)

| Stream Type | Before (IPv6 + QUIC + DFS Ch 100) | After (Network-Level Fixes) |
|---|---|---|
| Viral / cached 1080p (`aqz-KE-bpKQ`) | 89–95 Mbps | **92.6 Mbps** |
| Cold 445-view 1080p (`kyEa14PrZ_U`) | **0.85 Mbps** (buffering) | **51.6 Mbps** (**60× faster**) |
| Cold 66-view 1080p (`QKFmxG4p7bY`) | **Timeout / stall** | **66.1 Mbps** |
| Cold 1,271-view 1080p (`hRA_IEzfypU`) | **0.73 Mbps** (buffering) | **51.4 Mbps** (**70× faster**) |
| Cold 3,710-view 1080p (`1jJyx7yb6B4`) | **Timeout (IPv6) / 3.9 Mbps (IPv4)** | **91.1 Mbps** |
| Local AP jitter / 5 GHz TX errors | 6.5 ms stddev / 3,966 TX errors (15h) | **0.71 ms stddev / 0 new TX errors (2h)** |

---

## Agent & Developer Quick-Start Sequence

If you are an agent or developer auditing or setting up a similar network, run these read-only checks **first** before changing anything:

```bash
# 1. Inspect local host view (routes, IPv6 RAs/prefixes, ARP, Wi-Fi channel, QUIC)
route -n get default
ndp -rn                                # macOS: check for multiple pref=high IPv6 routers
ndp -pn                                # macOS: check if global 2405: prefix is advertised
arp -an                                # check for duplicate MACs / .2 collisions
networkQuality -s                      # macOS: measure downlink/uplink + bufferbloat RPM

# 2. Inspect both routers (read-only)
export JIO_HOST=192.168.1.250 JIO_USER=admin JIO_PASS='YOUR_AP_PASS' JIO_SCHEME=https
./jio-wcgi.sh radio-status
./jio-wcgi.sh verify

export CENTRUM_HOST=192.168.1.1 CENTRUM_USER=admin CENTRUM_PASS='YOUR_ROUTER_PASS'
./jio-centrum.sh status
./jio-centrum.sh verify
```

### Full Apply Order (Safe, Zero-Lockout Sequence)

```bash
# A. Main Jio Centrum Router (192.168.1.1) — inspect active Plume channels & optimize IPv4/IPv6 DHCP+DNS+QUIC
export CENTRUM_HOST=192.168.1.1 CENTRUM_USER=admin CENTRUM_PASS='YOUR_ROUTER_PASS'
./jio-centrum.sh status
./jio-centrum.sh optimize-all

# B. Dumb Jio AP (192.168.1.250) — lock to the OPPOSITE clean non-DFS block from 192.168.1.1 + neighbors
#    (e.g. Ch 149/80MHz + Ch 1/20MHz when 192.168.1.1/neighbors occupy UNII-1 36–48; or Ch 36/80MHz when Main is on 149–161)
export JIO_HOST=192.168.1.250 JIO_USER=admin JIO_PASS='YOUR_AP_PASS' JIO_SCHEME=https
JIO_WIFI_5G_CHANNEL=149 JIO_WIFI_24G_CHANNEL=1 JIO_WIFI_24G_SPACING=20MHz ./jio-wcgi.sh set-wifi-channel
./jio-wcgi.sh disable-mld

# C. End-to-end verification
./jio-centrum.sh verify
./jio-wcgi.sh verify
```

---

## What Stock Jio Firmware Cannot Fix (Next-Level Hardware Roadmap)

Even with both Jio boxes fully tuned, two limitations remain baked into stock Jio firmware:

1. **Uplink bufferbloat (~400 ms under full upload load / ~150 RPM):** Stock `JCOW404` lacks **CAKE / `fq_codel` SQM** (`wmm.html`, `dscpMapping.html`, `cosMapping.html`, and `policies.html` are all gated `401`). If CCTV cloud backups or heavy uploads saturate your uplink while streaming, latency spikes.
   - **Fix:** Place an **OpenWrt / GL.iNet / UniFi router** behind `192.168.1.1` using `JCOW404`'s built-in per-port **Bridge Mode (`bridgeMode.html`, `LAN 1–4`)** (or DMZ) running **SQM CAKE** shaped to ~90% of line rate (e.g. `75 Mbps down / 90 Mbps up`).
2. **Occasional peak-hour Jio IPv4 GGC peering dips & CGNAT (`10.x.x.x` WAN):** Standard JioFiber IPv4 WAN sits behind CGNAT (use Tailscale or Cloudflare Tunnel for inbound access), and on rare evenings Jio's IPv4 YouTube cache-miss backhaul can dip temporarily.
   - **Fix:** On an OpenWrt/GL.iNet main router, add a **Cloudflare WARP WireGuard interface** with policy-based routing (PBR) for `googlevideo.com` / `youtube.com` (keeping LAN and VPN/Tailscale subnets direct). This routes YouTube off Jio's ASN (`AS55836`) onto Google's direct India edge for every device on the network.
3. **Single-SSID roaming without a mesh controller:** If both `192.168.1.1` and `192.168.1.250` broadcast the same SSID without 802.11k/v/r coordination, walking between floors can cause clients to stick to the farther AP. Either give each floor a distinct SSID (e.g. `Ground_5G` vs `First_Floor`) or migrate both APs to a true mesh / controller system.
4. **No SSH/Telnet management shell:** Verified across all 80 `JCOW404` pages (`webManagement.html` only toggles `Block LMUI from WiFi`) and `JIDU6111` `/WCGI` — neither stock Jio firmware exposes SSH or Telnet management access.
