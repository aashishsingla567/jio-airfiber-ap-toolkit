# Jio AirFiber AP & Network Optimization Toolkit

Turn a Jio AirFiber / JioWRT IDU into a **dumb Wi‑Fi access point** behind a main router (`jio-wcgi.sh`) and apply **network-wide reliability & streaming optimizations** on a companion Jio Centrum main router (`jio-centrum.sh`) — all from the CLI, without relying on broken Bridge Mode UIs or per-machine hacks.

Tested on:
- **Dumb AP:** `JIDU6111` firmware `JIO_JIDU6J11_R2.0.18.2` (`/WCGI` JSON-RPC)
- **Main Router (companion):** `JCOW404` firmware `SRCMTF1_JCOW404_R3.19.3` (`/platform.cgi` TeamF1)

> True `setBridgeMode` RPCs return **HTTP 400** on `JIDU6111`. The working pattern is: **disable DHCP → move AP to a free high LAN IP (`.250`) → lock non-DFS Wi-Fi channels → disable MLD proxy → uplink LAN-to-LAN (WAN empty) → optimize the main router (`DHCP pool`, `DNS`, `QUIC UDP:443 block`, `IPv4-only mode`)**.

### Docs map (start here)

| File | Purpose |
|---|---|
| [README.md](README.md) | Step-by-step AP conversion runbook (`jio-wcgi.sh`) & quick reference |
| [OPTIMIZATION.md](OPTIMIZATION.md) | **Full end-to-end dual-router optimization playbook**, channel/IP plan, YouTube buffering root-cause analysis, and agent quick-start checklist |
| [FIRMWARE.md](FIRMWARE.md) | Verified RPCs, TeamF1 form quirks, and blocked methods for both `JIDU6111` and `JCOW404` |
| [jio-wcgi.sh](jio-wcgi.sh) | CLI automation for the dumb `JIDU6111` AP (`/WCGI`) |
| [jio-centrum.sh](jio-centrum.sh) | CLI companion automation for the `JCOW404` main router (`/platform.cgi`) |

---

## 2am checklist (copy this)

Assumptions:

- Main router already owns **`192.168.1.1`**
- Jio currently answers at **`192.168.1.1`** or **`192.168.31.1`** (factory default varies)
- You will pick a **free high static IP** like **`192.168.1.250`** (avoid `.2`—NVRs/cameras/DHCP often sit on low IPs)
- Your laptop has **Wi‑Fi only** (no Ethernet)

```text
[ ] 1. Join Jio Wi‑Fi (e.g. First_Floor)
[ ] 2. Install deps: bash, curl, python3
[ ] 3. doctor           → confirm https://HOST/WCGI works
[ ] 4. find-free-ip     → pick an unused high static IP (e.g. 192.168.1.250)
[ ] 5. Static Wi‑Fi IP on Mac (so you survive DHCP-off)
[ ] 6. disable-dhcp
[ ] 7. set-lan-ip       → 192.168.1.250 (preflights for IP conflicts)
[ ] 8. set-wifi-channel → lock 5 GHz Ch 149 (80MHz) + 2.4 GHz Ch 6 (20MHz)
[ ] 9. disable-mld      → disable MLD/IGMP proxy on dumb AP
[ ] 10. Unplug Jio WAN; cable main LAN → Jio LAN
[ ] 11. Mac Wi‑Fi back to DHCP; run ./jio-wcgi.sh verify
[ ] 12. (Companion) ./jio-centrum.sh optimize-all on 192.168.1.1 + reboot main router
```

---

## Prerequisites

```bash
git clone https://github.com/aashishsingla567/jio-airfiber-ap-toolkit.git
cd jio-airfiber-ap-toolkit
chmod +x jio-wcgi.sh jio-centrum.sh
```

Needs: `bash`, `curl`, `python3`.

Set credentials (use your real password; never commit it):

```bash
export JIO_USER=admin
export JIO_PASS='YOUR_PASSWORD'
export JIO_SCHEME=https
```

If the UI is still on the factory IP:

```bash
export JIO_HOST=192.168.31.1   # or whatever the sticker / UI shows
```

If you already moved LAN to `192.168.1.1` in the web UI:

```bash
export JIO_HOST=192.168.1.1
```

---

## Step 0 — Can you reach the API?

```bash
./jio-wcgi.sh doctor
```

You want something like:

- port **80** / **443** open
- `POST https://HOST/WCGI` `preLogin` → `"status":"OK"`

If HTTPS fails but HTTP redirects to HTTPS, keep `JIO_SCHEME=https`.

Optional inventory dump:

```bash
./jio-wcgi.sh dump
# reads out/<timestamp>/SUMMARY.txt
```

---

## Step 1 — Static Wi‑Fi on Mac (required before disabling DHCP)

Jio DHCP is about to be turned off. Without Ethernet you must set a manual address.

**System Settings → Network → Wi‑Fi → Details → TCP/IP → Manually**

While Jio is still at `192.168.1.1` (example):

| Field | Value |
|---|---|
| IP address | `192.168.1.10` |
| Subnet mask | `255.255.255.0` |
| Router | `192.168.1.1` |

Check:

```bash
ping -c 2 "$JIO_HOST"
```

---

## Step 2 — Disable Jio DHCP

```bash
export JIO_HOST=192.168.1.1    # your current Jio IP
export JIO_USER=admin
export JIO_PASS='YOUR_PASSWORD'
export JIO_SCHEME=https

./jio-wcgi.sh disable-dhcp
# type YES
```

Success looks like:

```text
dhcpMode: 1
dhcpStatus: False
```

---

## Step 3 — Move Jio off `.1` (avoid fighting the main router or `.2` devices)

Main router keeps `192.168.1.1`. Pick an **unused high IP** outside your DHCP/NVR range (check with `find-free-ip`, e.g. `192.168.1.250`). `set-lan-ip` automatically runs a LAN conflict check (`ping`, `arp`, ports 80/443) and aborts if another device already owns that IP.

```bash
./jio-wcgi.sh find-free-ip
export JIO_HOST=192.168.1.1
export JIO_LAN_IP=192.168.1.250

./jio-wcgi.sh set-lan-ip
# type YES
```

Then update Mac static config:

| Field | Value |
|---|---|
| IP address | `192.168.1.10` |
| Router | `192.168.1.250` |

Verify:

```bash
export JIO_HOST=192.168.1.250
./jio-wcgi.sh call getLanStatus
./jio-wcgi.sh call getLanIpv4Configuration
```

Expect `ipv4Address: 192.168.1.250` and `dhcpMode: "1"` / `dhcpStatus: false`.

Admin UI from now on: `https://192.168.1.250`

---

## Step 3b — Lock Wi‑Fi channels (non‑DFS 5 GHz + 20 MHz 2.4 GHz) & disable MLD

Out of the box, `channel` is `0` (`Auto`), which frequently picks **DFS Channel 100** (colliding with your main router or pausing for radar) and **40 MHz on 2.4 GHz**. Lock explicit non-overlapping channels (`149` at `80MHz` on 5 GHz and `6` at `20MHz` on 2.4 GHz — leaving Ch `36` and Ch `1` for your main router) and turn off MLD proxy:

```bash
./jio-wcgi.sh radio-status
JIO_WIFI_5G_CHANNEL=149 JIO_WIFI_24G_CHANNEL=6 JIO_WIFI_24G_SPACING=20MHz ./jio-wcgi.sh set-wifi-channel
# type YES
./jio-wcgi.sh disable-mld
```

---

## Step 4 — Cable it as an AP (not a router)

**Critical wiring**

1. **Unplug** anything from the Jio **WAN** port (leave WAN empty).
2. Cable: **main router LAN port → Jio LAN port**.

```text
[Internet]──[Main router 192.168.1.1]
                    │ LAN
                    │
              [Jio LAN]  Wi‑Fi SSID (5 GHz Ch 149)
              (192.168.1.250, DHCP off)
                    │
              [Phones / laptops]
```

Do **not** use the Jio WAN port for this firmware path. Bridge RPCs are unavailable; LAN‑to‑LAN is what works.

---

## Step 5 — Clients use the main router again

On the Mac Wi‑Fi TCP/IP: switch back to **Using DHCP**, toggle Wi‑Fi off/on.

```bash
ipconfig getifaddr en0          # or your Wi‑Fi iface
route -n get default | grep gateway
ping -c 2 192.168.1.1
ping -c 2 1.1.1.1

# Full AP + gateway + ARP + Wi‑Fi channel + IPv6 RA sanity check:
export JIO_HOST=192.168.1.250
./jio-wcgi.sh verify
```

**Success**

| Check | Expected |
|---|---|
| Mac IP | `192.168.1.x` from main router |
| Gateway | `192.168.1.1` (main router) |
| Ping main router | OK |
| Ping `1.1.1.1` | OK |
| `verify` | No ARP conflict, `dhcpStatus: false`, 5 GHz on non-DFS channel |

---

## Step 6 — Optimize the Companion Main Router (`jio-centrum.sh`)

Even with the dumb AP configured cleanly, `JIDU6111` firmware cannot stop broadcasting `pref=high` link-local IPv6 RAs, and Jio IPv6/QUIC paths frequently throttle uncached YouTube streams. If your main router is a **Jio Centrum (`JCOW404`)** at `192.168.1.1`, run the companion helper to apply all network-wide fixes for every device on your LAN:

```bash
export CENTRUM_HOST=192.168.1.1
export CENTRUM_USER=admin
export CENTRUM_PASS='YOUR_MAIN_ROUTER_PASSWORD'

./jio-centrum.sh status
./jio-centrum.sh optimize-all
./jio-centrum.sh verify
```

See [OPTIMIZATION.md](OPTIMIZATION.md) for the complete architecture, measured before/after benchmarks, and OpenWrt/SQM/WARP roadmap.

---

## Day‑2 notes

- Keep Jio DHCP **off** forever in this setup.
- Keep Jio WAN **empty**.
- Keep 5 GHz locked off DFS/Auto (e.g. Ch `149` at `80MHz`) so it does not overlap the main router.
- Admin: `https://192.168.1.250` with your admin password.
- If an IPv4 conflict ever locks you out of the admin IP, connect over IPv6 link-local (`ndp -rn` / `dns-sd -B _http._tcp` to find its `fe80::...%en0`):
  `JIO_URL='https://[fe80::...%25en0]/WCGI' ./jio-wcgi.sh set-lan-ip`
- Optional discovery: `./jio-wcgi.sh dump` or `./jio-wcgi.sh call getAccessPoints`

See [FIRMWARE.md](FIRMWARE.md) for which RPCs work on this IDU build.

---

## Command reference

```bash
# Dumb AP (JIDU6111 /WCGI)
./jio-wcgi.sh doctor             # connectivity + preLogin
./jio-wcgi.sh find-free-ip       # scan .250-.230 for an unused static LAN IP
./jio-wcgi.sh dump               # inventory → out/<timestamp>/SUMMARY.txt
./jio-wcgi.sh disable-dhcp       # dhcpMode=1 (None)
./jio-wcgi.sh set-lan-ip         # requires JIO_LAN_IP=... (checks for conflicts first)
./jio-wcgi.sh radio-status       # inspect 5 GHz / 2.4 GHz channels, spacing, TX power
./jio-wcgi.sh set-wifi-channel   # lock 5 GHz off Auto/DFS (default Ch 149 / 80MHz) + optional 2.4 GHz
./jio-wcgi.sh disable-mld        # disable IPv6 MLD / IGMP proxy
./jio-wcgi.sh verify             # check gateway, ARP match, DHCP off, radios, IPv6 RAs, QUIC
./jio-wcgi.sh call METHOD [JSON_PARAMS]
./jio-wcgi.sh probe              # optional hidden-feature probes
./jio-wcgi.sh probe-bridge       # proves bridge RPCs are 400 on this firmware

# Companion Main Router (Jio Centrum JCOW404 /platform.cgi)
./jio-centrum.sh status          # read-only firmware, WAN/LAN stats, IP mode, DHCP, DNS, Wi-Fi, firewall
./jio-centrum.sh set-lan-dhcp    # pool .30-.240, 24h lease, Cloudflare DNS (1.1.1.1 / 1.0.0.1)
./jio-centrum.sh set-wifi        # lock 5 GHz Ch 36 (80MHz) + 2.4 GHz Ch 1 (20MHz)
./jio-centrum.sh block-quic      # drop outbound UDP:443 (QUIC) network-wide
./jio-centrum.sh set-ipv4-only   # switch IP Mode to IPv4-only (reboot main router to stop radvd)
./jio-centrum.sh optimize-all    # run all 4 main-router optimizations in safe order
./jio-centrum.sh verify          # host-side ping/jitter, QUIC probe, IPv6 RA/prefix check
```

Environment:

| Variable | Meaning |
|---|---|
| `JIO_HOST` | Router IP (default `192.168.1.1`) |
| `JIO_USER` / `JIO_PASS` | Web UI credentials |
| `JIO_SCHEME` | `https` or `http` |
| `JIO_URL` | Full override, e.g. `https://192.168.1.250/WCGI` or `https://[fe80::...%25en0]/WCGI` |
| `JIO_LAN_IP` | New LAN IP for `set-lan-ip` |
| `JIO_SUBNET` | Subnet prefix for `find-free-ip` (default inferred from `JIO_HOST`) |
| `JIO_FORCE=1` | Bypass IP conflict check in `set-lan-ip` / `disable-dhcp` |
| `JIO_WIFI_5G_CHANNEL` | 5 GHz channel for `set-wifi-channel` (default `149`) |
| `JIO_WIFI_5G_SPACING` | 5 GHz width (`20MHz`, `40MHz`, `80MHz`; default `80MHz`) |
| `JIO_WIFI_5G_POWER` | 5 GHz TX power (`100`, `75`, `50`, `25`, `15`; default `100`) |
| `JIO_WIFI_24G_CHANNEL` | Optional 2.4 GHz channel (`1`–`11`) for `set-wifi-channel` |
| `JIO_YES=1` | Skip interactive YES prompts |
| `JIO_TOKEN` | Reuse an existing Bearer token |

Outputs land in `out/<timestamp>/` (gitignored). Do not publish that folder.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `preLogin` / doctor can’t connect | Wrong IP or IPv4 collision (e.g. NVR owns `.2`); use `JIO_URL='https://[fe80::...%25en0]/WCGI'` |
| HTTP 400 on `setBridgeMode` | Expected — use DHCP‑off + LAN‑to‑LAN instead |
| `set-lan-ip` aborts with `CONFLICT` | Another LAN device owns that IP; run `./jio-wcgi.sh find-free-ip` and pick `.250` |
| After `disable-dhcp`, Wi‑Fi has no IP | Set Mac static IP (Step 1) |
| Can’t open UI after `set-lan-ip` | Browse/export `JIO_HOST` to the **new** IP; update Mac router field |
| No internet after cabling | WAN must be empty; uplink on **LAN**; Mac on DHCP; gateway should be main router |
| IP conflict / weird ARP | Main and Jio must not share `.1` or an NVR/camera IP like `.2` |
| High ping / YouTube stalls on Wi‑Fi | Run `./jio-wcgi.sh radio-status`; move 5 GHz off Auto/DFS Ch 100 onto Ch `149` or `36` |
| Login fails | Check password; factory default may still be active; `dump`/`doctor` first |

---

## Safety / disclaimer

- This talks to **your** router’s local admin API on your LAN.
- Changing LAN IP or DHCP can temporarily cut management access — use static Wi‑Fi first.
- No warranty; firmware builds differ. If `doctor`/`dump` look different, adapt carefully.
- Never commit `JIO_PASS`, tokens, or `out/` dumps.
