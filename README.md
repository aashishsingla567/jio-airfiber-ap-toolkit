# Jio AirFiber AP toolkit

Turn a Jio AirFiber / JioWRT IDU into a **dumb Wi‑Fi access point** behind another router — using the device JSON‑RPC API (`/WCGI`), without relying on a missing Bridge Mode UI.

Tested on: **JIDU6111** firmware **JIO_JIDU6J11_R2.0.18.2** (product type IDU).

> True `setBridgeMode` RPCs return **HTTP 400** on this firmware. The working approach is: **disable DHCP → give the Jio a free LAN IP → uplink on a LAN port (not WAN)**.

---

## 2am checklist (copy this)

Assumptions:

- Main router already owns **`192.168.1.1`**
- Jio currently answers at **`192.168.1.1`** or **`192.168.31.1`** (factory default varies)
- You will move the Jio to **`192.168.1.2`**
- Your laptop has **Wi‑Fi only** (no Ethernet)

```text
[ ] 1. Join Jio Wi‑Fi (e.g. First_Floor)
[ ] 2. Install deps: bash, curl, python3
[ ] 3. doctor  → confirm https://HOST/WCGI works
[ ] 4. Static Wi‑Fi IP on Mac (so you survive DHCP-off)
[ ] 5. disable-dhcp
[ ] 6. set-lan-ip → 192.168.1.2
[ ] 7. Unplug Jio WAN; cable main LAN → Jio LAN
[ ] 8. Mac Wi‑Fi back to DHCP; confirm gateway 192.168.1.1 + internet
```

---

## Prerequisites

```bash
git clone https://github.com/aashishsingla567/jio-airfiber-ap-toolkit.git
cd jio-airfiber-ap-toolkit
chmod +x jio-wcgi.sh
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

## Step 3 — Move Jio off `.1` (avoid fighting the main router)

Main router keeps `192.168.1.1`. Jio becomes `192.168.1.2` (pick another free `.x` if `.2` is taken).

```bash
export JIO_HOST=192.168.1.1
export JIO_LAN_IP=192.168.1.2

./jio-wcgi.sh set-lan-ip
# type YES
```

Then update Mac static config:

| Field | Value |
|---|---|
| IP address | `192.168.1.10` |
| Router | `192.168.1.2` |

Verify:

```bash
export JIO_HOST=192.168.1.2
./jio-wcgi.sh call getLanStatus
./jio-wcgi.sh call getLanIpv4Configuration
```

Expect `ipv4Address: 192.168.1.2` and `dhcpMode: "1"` / `dhcpStatus: false`.

Admin UI from now on: `https://192.168.1.2`

---

## Step 4 — Cable it as an AP (not a router)

**Critical wiring**

1. **Unplug** anything from the Jio **WAN** port (leave WAN empty).
2. Cable: **main router LAN port → Jio LAN port**.

```text
[Internet]──[Main router 192.168.1.1]
                    │ LAN
                    │
              [Jio LAN]  Wi‑Fi SSID
              (192.168.1.2, DHCP off)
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
```

**Success**

| Check | Expected |
|---|---|
| Mac IP | `192.168.1.x` from main router (not only `.2`) |
| Gateway | `192.168.1.1` (main router) |
| Ping main router | OK |
| Ping `1.1.1.1` | OK |

---

## Day‑2 notes

- Keep Jio DHCP **off** forever in this setup.
- Keep Jio WAN **empty**.
- Admin: `https://192.168.1.2` with your admin password.
- Optional discovery: `./jio-wcgi.sh dump` or `./jio-wcgi.sh call getAccessPoints`

See [FIRMWARE.md](FIRMWARE.md) for which RPCs work on this IDU build.

---

## Command reference

```bash
./jio-wcgi.sh doctor          # connectivity + preLogin
./jio-wcgi.sh dump            # inventory → out/<timestamp>/SUMMARY.txt
./jio-wcgi.sh disable-dhcp    # dhcpMode=1 (None)
./jio-wcgi.sh set-lan-ip      # requires JIO_LAN_IP=...
./jio-wcgi.sh call METHOD [JSON_PARAMS]
./jio-wcgi.sh probe           # optional hidden-feature probes
./jio-wcgi.sh probe-bridge    # proves bridge RPCs are 400 on this firmware
```

Environment:

| Variable | Meaning |
|---|---|
| `JIO_HOST` | Router IP (default `192.168.1.1`) |
| `JIO_USER` / `JIO_PASS` | Web UI credentials |
| `JIO_SCHEME` | `https` or `http` |
| `JIO_URL` | Full override, e.g. `https://192.168.1.2/WCGI` |
| `JIO_LAN_IP` | New LAN IP for `set-lan-ip` |
| `JIO_YES=1` | Skip interactive YES prompts |
| `JIO_TOKEN` | Reuse an existing Bearer token |

Outputs land in `out/<timestamp>/` (gitignored). Do not publish that folder.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `preLogin` / doctor can’t connect | Wrong IP; try `192.168.31.1`; run `doctor`; force `JIO_SCHEME=https` |
| HTTP 400 on `setBridgeMode` | Expected — use DHCP‑off + LAN‑to‑LAN instead |
| After `disable-dhcp`, Wi‑Fi has no IP | Set Mac static IP (Step 1) |
| Can’t open UI after `set-lan-ip` | Browse/export `JIO_HOST` to the **new** IP; update Mac router field |
| No internet after cabling | WAN must be empty; uplink on **LAN**; Mac on DHCP; gateway should be main router |
| IP conflict / weird ARP | Main and Jio must not both be `.1` |
| Login fails | Check password; factory default may still be active; `dump`/`doctor` first |

---

## Safety / disclaimer

- This talks to **your** router’s local admin API on your LAN.
- Changing LAN IP or DHCP can temporarily cut management access — use static Wi‑Fi first.
- No warranty; firmware builds differ. If `doctor`/`dump` look different, adapt carefully.
- Never commit `JIO_PASS`, tokens, or `out/` dumps.
