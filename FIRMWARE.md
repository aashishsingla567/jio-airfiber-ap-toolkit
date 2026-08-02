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
| `getAccessPoints` | Lists PRIMARY_2G / PRIMARY_5G / PRIMARY_AP even when UI hides Access Points |
| `getApplicationsStatus` | Flags including `bridgeMode`, `upnp` (read-only status) |
| `supportGetDeviceDeployMode` | e.g. `deviceMode: mod` |
| `getIpMode` / `setIpMode` | IPv4-only vs dual-stack — **not** bridge |

## What does **not** work on this IDU build

These return **HTTP 400** with an empty body (method not exposed / blocked server-side), even though the SPA still contains the React pages:

- `getBridgeMode` / `setBridgeMode`
- `getUpnpConfiguration` / `setUpnpConfiguration`
- `getWebManagement` / related
- `getWiFiConfigurationStatus`
- `getDropInvalidConnectionsStatus`
- Invented helpers like `getRoutingMode` / `setRoutingMode`

`getApplicationsStatus.bridgeMode` stays `false`; setting bridge via RPC does not change it.

## Implication for “AP mode”

Do **not** wait for Bridge Mode UI/RPC.

Working pattern:

1. `dhcpMode=1` (disable DHCP on the Jio)
2. Static LAN IP on the main LAN (e.g. `192.168.1.2` if the main router is `.1`)
3. Uplink on a **LAN** port; leave **WAN** empty
4. Clients DHCP from the main router; Wi‑Fi is already L2-bridged to LAN in normal gateway firmware

## Other bundle findings (not required for AP)

- Feature flags gate UI (`BRIDGE_MODE`, `ACCESS_POINTS`, `UPNP_*`, …) via `isFeatureSupported`
- SSH/Telnet appear only as firewall *service type* labels, not enablement APIs
- Support/deploy helpers: `supportLogin`, `supportGetDeviceDeployMode`, `supportSetDeviceDeployMode`
- Default factory href in one build: `https://192.168.31.1`
