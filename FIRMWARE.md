# Firmware notes (JioWRT IDU)

Observations from reversing the web UI bundle and probing a live **JIDU6111** on **JIO_JIDU6J11_R2.0.18.2**.

## API

- Endpoint: `POST /WCGI`
- Protocol: JSON-RPC 2.0  
  `{ "jsonrpc":"2.0", "method":"...", "params":{...}, "id":"1" }`
- Auth: `login` → Bearer token in `Authorization` header (and sometimes `params.authHeader`)
- Scheme: HTTPS (HTTP often 307-redirects to HTTPS)
- UI product profile in the bundle: `idu` / common feature flags (many Advanced pages hidden)

## What works (useful for AP mode)

| Method | Notes |
|---|---|
| `preLogin` / `login` / `logout` | Session |
| `getLanIpv4Configuration` / `setLanIpv4Configuration` | `dhcpMode`: `"1"` = None, `"2"` = DHCP Server |
| `getLanStatus` | `dhcpStatus` boolean |
| `getWanStatus` / `getWanIpv4Configuration` | Status / WAN config |
| `getWirelessConfiguration` / `setWirelessConfiguration` | Single-SSID style config |
| `getBasic5RadioParams` / `setBasic5RadioParams` | 5 GHz radio (`wirelessMode`: `"ax"`, `channelSpacing`: `"20MHz"\|"40MHz"\|"80MHz"`, `channel`: `"0"\|"36"\|"40"\|"44"\|"48"\|"149"\|"153"\|"157"\|"161"\|"165"`, `maximumTransmitPower`: `"100"\|"75"\|"50"\|"25"\|"15"`) |
| `getBasic24RadioParams` / `setBasic24RadioParams` | 2.4 GHz radio (`channelSpacing`: `"20MHz"\|"40MHz"`, `channel`: `"0"`..`"11"`, `maximumTransmitPower`: `"100"\|"75"\|"50"\|"25"\|"15"`) |
| `getAccessPoints` | Lists PRIMARY_2G / PRIMARY_5G / PRIMARY_AP even when UI hides Access Points |
| `getApplicationsStatus` | Flags including `bridgeMode`, `upnp` (read-only status) |
| `supportGetDeviceDeployMode` | e.g. `deviceMode: mod` |
| `getIpMode` / `getLanIpv6Configuration` / `getWanIpv6Configuration` | Read IPv6 config (`ipMode: "1"` = IPv4-only, `dhcpv6Mode: "1"`) |
| `getMldProxyConfiguration` / `setMldProxyConfiguration` | Toggle MLD proxy (`{"mldStatus": false}`) |

## What does **not** work on this IDU build

These return **HTTP 400** with an empty body (or `Invalid request`), even though the SPA still contains the React pages:

- `getBridgeMode` / `setBridgeMode`
- `getUpnpConfiguration` / `setUpnpConfiguration`
- `getWebManagement` / related
- `getWiFiConfigurationStatus`
- `getDropInvalidConnectionsStatus`
- `getRadvdConfiguration` / `setRadvdConfiguration`
- `setLanIpv6Configuration` / `setWanIpv6Configuration` (blocked when `ipMode === "1"` and returns HTTP 400 on IDU)
- `setIpMode` (returns `Invalid request` on IDU `deviceMode: "mod"`)
- `getBackupConfiguration` / `getAvailableVlans` / `getVlanMembership`
- Invented helpers like `getRoutingMode` / `setRoutingMode`

`getApplicationsStatus.bridgeMode` stays `false`; setting bridge via RPC does not change it.

### IPv6 Router Advertisement quirk on IDU (`JIDU6111`)

Even when `getIpMode` is `"1"` (`IPv4 only mode`) and `dhcpv6Mode` is `"1"`, the `JIDU6111` `R2.0.18.2` IDU firmware continues sending periodic link-local IPv6 Router Advertisements (`fe80::...`, `pref=high`, 2h lifetime, `flags=O` without a prefix) on `br-lan`, because `setRadvdConfiguration` and `setLanIpv6Configuration` are blocked on `IDU`. Clients still learn the global IPv6 prefix and default route from the main router (`flags=OT` with `/64` prefix), so IPv6 continues working via the main router — use `./jio-wcgi.sh verify` to confirm `route -n get -inet6 default` points to your main router's link-local address.

## Implication for “AP mode”

Do **not** wait for Bridge Mode UI/RPC.

Working pattern:

1. `dhcpMode=1` (disable DHCP on the Jio)
2. Static LAN IP in an unused high range (e.g. `192.168.1.250`, outside `.2`–`.200` DHCP/NVR/camera pools)
3. Set 5 GHz Wi-Fi to an explicit non-DFS channel (`149` or `36` at `80MHz`) so `Auto` doesn't pick DFS Ch 100 or overlap the main router
4. Uplink on a **LAN** port; leave **WAN** empty
5. Clients DHCP from the main router; Wi‑Fi is already L2-bridged to LAN in normal gateway firmware

## Other bundle findings (not required for AP)

- Feature flags gate UI (`BRIDGE_MODE`, `ACCESS_POINTS`, `UPNP_*`, …) via `isFeatureSupported`
- SSH/Telnet appear only as firewall *service type* labels, not enablement APIs
- Support/deploy helpers: `supportLogin`, `supportGetDeviceDeployMode`, `supportSetDeviceDeployMode`
- Default factory href in one build: `https://192.168.31.1`

---

# Companion Main Router Notes (Jio Centrum `JCOW404` / TeamF1)

Observations from probing a live **Jio Centrum Home Gateway (`JCOW404`)** on **SRCMTF1_JCOW404_R3.19.3** behind GPON Fiber, automated in [jio-centrum.sh](jio-centrum.sh).

## API & Auth

- Endpoint: `http://192.168.1.1/platform.cgi` (classic TeamF1 form-POST CGI, `GET ?page=<name>.html`)
- Login fields: `thispage=index.html`, `users.username`, `users.password`, `button.login.users.dashboard=Login`
- Rate limit: **5 failed logins trigger a 600-second (10-minute) lockout**.
- Always log out cleanly (`button.logout.users.index=Logout`) to avoid leaving an active session that triggers `tf1_forcedLoginForm`.

## Critical TeamF1 Firmware Quirks

1. **CSRF token per page:** Every form includes a single-use `<input type="hidden" name="token" value="...">`. Fetch the page immediately before POSTing and submit that exact token.
2. **Disabled fields trigger `INVALID_PARAMETERS`:** TeamF1 CGI rejects form keys that the browser UI disables in JavaScript:
   - On `lanIPv4Config.html`: omit `PrimaryDns`, `SecondaryDns`, and `relayGw` when `DNSServers` is `1` (Proxy) or `2` (ISP); include `PrimaryDns` + `SecondaryDns` only when `DNSServers=3` (Custom).
   - On `firewallRules.html`: omit `SourceAddressStart/End` and `DestinationAddressStart/End` when `SourceAddressType=0` / `DestinationAddressType=0` (`Any`).
3. **Unlisted/gated pages invalidate the session cookie:** Requesting pages hidden by feature flags (e.g. `bandwidthProfiles.html`, `qosConfig.html`, `wmmConfig.html`) returns `401 Unauthorized` and immediately drops the active session. Stick to verified pages only.
4. **Firewall iptables reload delay:** Adding a `DROP` rule on `firewallRules.html` (such as `QUIC_UDP443` on `UDP:443`) returns `Operation succeeded` immediately, but iptables enforcement takes ~10–15 seconds to kick in.
5. **`ipMode.html` (`IPv6Enable=0`) GPON/TR-069 quirk:** On `JCOW404` GPON builds, `IPv6Enable=0` persists in config and hides IPv6 from `dashboard.html`, **but Jio's GPON/TR-069 stack still re-advertises the ISP `/64` IPv6 prefix after reboot** — and setting `IPv6Enable=0` locks out `firewallRulesIPv6.html` (`Please Set IP Mode to IPv4/IPv6`). Keep `JCOW404` in dual-stack (`IPv6Enable=1`) if you want to manage `firewallRulesIPv6.html` rules (such as `Direction=Outbound` `QUIC_UDP443` `DROP`).
6. **Plume cloud radio auto-channel (`tf1_hidden_plumeRadio=1`):** Verified live — Jio's Plume cloud daemon resets `JCOW404` back to `configured=0` (`Auto`) after reboot (typically picking 5 GHz `157/80` + 2.4 GHz `Ch 6`). Because the dumb `JIDU6111` AP has no WAN, Plume cannot touch it: inspect `JCOW404`'s active channels via `./jio-centrum.sh status`, then lock `JIDU6111` to the **opposite** non-DFS block (`Ch 36 / 80MHz` + `Ch 1 / 20MHz`).
7. **No SQM / WireGuard on stock build:** `qosConfig.html`, `wmmConfig.html`, and `bandwidthProfiles.html` are gated/unavailable on `SRCMTF1_JCOW404_R3.19.3`; use a downstream OpenWrt/GL.iNet router for CAKE SQM or WireGuard policy routing.
