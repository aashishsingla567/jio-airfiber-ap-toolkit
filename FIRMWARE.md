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
   - On `lanIPv6Config.html`: in stateless DHCPv6 mode (`dhcpMode=1`, `dhcpv6Mode=1`), omit disabled `relayGw` and `dhcpLeaseTime`; include `PrimaryDns` + `SecondaryDns` only when `DNSServers=3` (Custom).
   - On `firewallRules.html` / `firewallRulesIPv6.html`: omit `SourceAddressStart/End` and `DestinationAddressStart/End` when `SourceAddressType=0` / `DestinationAddressType=0` (`Any`).
3. **Referer header required:** Requests to `/platform.cgi` without `Referer: http://192.168.1.1/platform.cgi` return `401 Unauthorized`.
4. **Unlisted/gated pages invalidate the session cookie:** Requesting pages hidden by feature flags (e.g. `wmm.html`, `wps.html`, `rdvd.html`, `dscpMapping.html`, `radioadvancedConfig5GHz.html`) returns `401 Unauthorized` and immediately drops the active session. Stick to verified pages only.
5. **Firewall iptables reload delay:** Adding a `DROP` rule on `firewallRules.html` (such as `QUIC_UDP443` on `UDP:443`) returns `Operation succeeded` immediately, but iptables enforcement takes ~10–15 seconds to kick in.
6. **`ipMode.html` auto-reboot & GPON/TR-069 quirk:**
   - Saving a change on `ipMode.html` triggers an automatic router reboot.
   - Even with `IPv6Enable=0`, Jio's GPON/TR-069 stack still re-advertises the ISP `/64` IPv6 prefix after reboot — and `IPv6Enable=0` locks out `lanIPv6Config.html`, `firewallRulesIPv6.html`, `lanIPv6AddressPools.html`, `lanIPv6PrefixLength.html`, and `prefixList.html` (`Please Set IP Mode to IPv4/IPv6`). Keep `JCOW404` in dual-stack (`IPv6Enable=1`) so you can manage IPv6 LAN DNS and IPv6 outbound firewall rules.
   - **Post-reboot IPv4 DHCP DNS reset:** On reboot, `JCOW404` preserves the DHCP pool range (`.30–.240`), custom services, and IPv4/IPv6 firewall rules, **but resets IPv4 `DNSServers` back to `1` (`DNS Proxy`) and lease time to `1h`** (even though `PrimaryDns`/`SecondaryDns` values stay saved). Re-run `./jio-centrum.sh set-lan-dhcp` after any reboot.
7. **`lanIPv6Config.html` factory defaults:** Ships with `DNSServers=1` (`Use DNS Proxy` → ISP DNS) and `DomainName=www.google.com` (injecting `search domain: www.google.com` onto LAN clients). Run `./jio-centrum.sh set-lan-ipv6` to switch to Cloudflare IPv6 DNS (`2606:4700:4700::1111` / `::1001`) and `DomainName=home.arpa` (RFC 8375).
8. **Plume cloud dynamic channel hops (`tf1_hidden_plumeRadio=1`):** Verified live — Jio's Plume cloud daemon resets `JCOW404` back to `configured=0` (`Auto`) and can hop 5 GHz between UNII-3 (`Ch 157/80`) and UNII-1 (`Ch 44/80`). Because the dumb `JIDU6111` AP has no WAN, Plume cannot touch it: always inspect both `./jio-centrum.sh status` and local neighbor Wi-Fi channels (`system_profiler SPAirPortDataType` on macOS), then lock `JIDU6111` to the cleaner opposite non-DFS 80 MHz block (`Ch 149/80` vs `Ch 36/80`).
9. **Per-port Bridge Mode (`bridgeMode.html`) IS exposed:** Stock `SRCMTF1_JCOW404_R3.19.3` exposes `bridgeMode.html` with per-port selection (`LAN 1`–`LAN 4`) and `vlanId1`–`vlanId10` fields, providing a clean path to hang an OpenWrt/CAKE SQM router off a dedicated LAN port.
10. **No SSH/Telnet, SQM, or WireGuard on stock build:** `webManagement.html` exposes only a single toggle (`Block LMUI from WiFi`). All QoS/WMM/DSCP/CoS/advanced-radio/radvd/IGMP/MLD pages are gated (`401`); use a downstream OpenWrt/GL.iNet router (via `bridgeMode.html` or DMZ) for CAKE SQM or WireGuard policy routing. Note also that standard JioFiber IPv4 WAN uses CGNAT (`10.x.x.x`), so inbound remote access should use Tailscale / Cloudflare Tunnel rather than IPv4 port forwarding.

## Complete `JCOW404` Web UI Page Audit (`SRCMTF1_JCOW404_R3.19.3`)

Audited all **80 pages** referenced in the rendered menu tree and `js/menuSearchList.js`:

- **42 visible menu & sub-tab pages (accessible):**
  - *Status:* `dashboard.html`, `deviceStatus.html`, `lanStatus.html`, `wanStatus.html`, `wirelessStatus.html`, `deviceStatistics.html`, `lanDhcpLeasedClients.html`, `wirelessClients.html`
  - *Network & Routing:* `lanIPv4Config.html`, `lanIPv4ReservedIPs.html`, `lanIPv6Config.html`, `ipMode.html`, `routingMode.html`, `bridgeMode.html`, `staticRouting.html`, `ipv6Routing.html`
  - *Wireless:* `accessPoints.html`, `profiles.html`, `channelSpacing.html` (2.4 GHz `20MHz` / `20/40MHz`)
  - *Security & Firewall:* `defaultPolicy.html`, `firewallRules.html`, `firewallRulesIPv6.html`, `customServices.html`, `portForwarding.html`, `dmzHost.html`, `dmzV6Host.html`, `dosDDoSPrevention.html` (`TcpSynFloodEnable=1/128`, `UdpFloodEnable=0/64`, `IcmpEchoFloodEnable=0/20`, `IcmpNotificationFloodEnable=0/20`), `vpnPassthrough.html` (`IpsecPtStatus=1`), `contentFiltering.html`, `approvedUrls.html`, `blockedKeywords.html`, `clientAccessControl.html`, `schedules.html`
  - *Administration & Diagnostics:* `users.html`, `changePassword.html`, `webManagement.html` (`Block LMUI from WiFi` only), `dateAndTime.html` (NTP), `upgradeViaNetwork.html`, `factoryDefault.html`, `disks.html`, `diagnostics.html` (Ping, Ping6, nslookup, IPv4/IPv6 routing tables), `diagnosticsPtrace.html` (WAN/LAN packet capture)
- **7 hidden-from-menu but directly accessible pages (`?page=...`):**
  - `radioBasicConfig5GHz.html`, `radioBasicConfig24GHz.html`, `portVlan.html`, `lanIPv6AddressPools.html`, `lanIPv6PrefixLength.html`, `prefixList.html`, `lanIPv4DhcpVendorClass.html`
- **31 definitively gated (`401 Unauthorized` + session drop) pages:**
  - `radioBasicConfig.html`, `radioadvancedConfig.html`, `radioadvancedConfig24GHz.html`, `radioadvancedConfig5GHz.html`, `wmm.html`, `wps.html`, `wifiOnOff.html`, `wirelessStatistics.html`, `igmpProxySetup.html`, `mldSetup.html`, `rdvd.html`, `dropInvalidConnections.html`, `specificAttacks.html`, `dscpMapping.html`, `cosMapping.html`, `dscpToCosMapping.html`, `policies.html`, `serverSettings.html`, `easyMesh.html`, `wanIPv4Config.html`, `wanIpv6Config.html`, `wanPortType.html`, `vlanSettings.html`, `vlanWan.html`, `macFiltering.html`, `accessPointsMacFilter.html`, `accessPointsStatus.html`, `allot.html`, `apGroupName.html`, `imsDomains.html`, `unauthorizedUsage.html`
