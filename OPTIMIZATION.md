# Check the two-router network

Use the JCOW404 at `192.168.1.1` as the gateway and DHCP server. The JIDU6111 at `192.168.1.250` connects LAN to LAN. Leave its WAN port empty. The reference DHCP pool runs from `.30` through `.240` with a 24-hour lease. Reserve lower addresses for static devices and check for conflicts before assigning a high address.

## Check the network after a restart

Keep [host_check.py](host_check.py) beside the shell scripts. Set `CENTRUM_PASS` and `JIO_PASS` from your password manager to include authenticated readback. Run one command at a time. Stop after a login failure. Five failures can lock the admin account for ten minutes.

```bash
CENTRUM_SCHEME=https ./jio-centrum.sh verify
JIO_HOST=192.168.1.250 JIO_SCHEME=https ./jio-wcgi.sh verify
```

| Check | Expected result | If it differs |
| --- | --- | --- |
| AP | DHCP off, both WAN states false, management address outside the pool | Check the cable and [AP setup](README.md) before changing the gateway. |
| Saved IPv4 DNS | Custom DNS with `1.1.1.1` and `1.0.0.1` | Check pool and lease values before using `set-lan-dhcp`. It writes all three settings. |
| Saved IPv6 DNS | Custom DNS with `2606:4700:4700::1111` and `2606:4700:4700::1001` | Check the IPv6 LAN page. A successful save can leave the previous DHCPv6 values in use. |
| DHCP on macOS | The lease on the default interface lists the intended resolvers | Check a renewed lease. If IPv6 is unobserved, use a dual-stack client. A router address identifies a proxy whose upstream needs separate verification. |
| Actual DNS use | Check `scutil --dns` for scoped resolvers and the browser for secure DNS overrides | A manual resolver can hide DHCP drift. Check a second client that uses automatic DNS. |

On macOS, `networksetup -setv6linklocal Wi-Fi` affects the entire Wi-Fi service across networks. Restore automatic IPv6 with `networksetup -setv6automatic Wi-Fi` when you need it. Either change can interrupt connections. On this GPON build, switching the router to IPv4-only can hide IPv6 firewall controls while clients still receive router advertisements. See [firmware notes](FIRMWARE.md).

## Check radio overlap

Compare both active channels and widths. At 80 MHz, channels 149 and 157 share the 149 to 161 block. Channels 36 to 48 form a separate block. At 20 MHz on 2.4 GHz, start with channels 1, 6, or 11.

Check interference where clients actually connect. A distant radio on the same block can cause less contention than a strong neighbor on the other block. Compare gateway loss and latency in the same room before and after one change. Recheck after the radios settle and after the next restart. An Auto warning means the channel can change. On `JCOW404`, `tf1_hidden_plumeRadio=1` can hop 5 GHz between UNII-3 (`157/80`) and UNII-1 (`44/80`).

## Investigate playback stalls

Open **Stats for nerds** on the affected video. Record the codec, resolution, buffer health, and dropped frames when a stall occurs. Compare a second video and a simultaneous gateway ping. If latency rises only during heavy uploads, pause or limit the upload at its source.

For range tests, record the HTTP code, curl exit status, requested and received bytes, time to first byte, and total time. Count partial transfers and timeouts as failures. Rotate format order and use fresh ranges. The same percentage of two variable-bitrate files can represent different playback times. A faster repeat is consistent with caching, but it cannot identify which cache served the request.

Check UDP policy separately. The two QUIC rules affect every client. A UDP timeout alone cannot establish that the router dropped a packet. The January 1 comparison saw stalls over both TCP and QUIC. Leave firewall rules alone during diagnosis.

## Historical samples

These samples combined changes to IPv6, transport, and Wi-Fi. Cache state and test order were uncontrolled. They cannot isolate a cause or predict continuous playback.

| Stream Type | Earlier sample | Later sample |
|---|---|---|
| Viral / cached 1080p (`aqz-KE-bpKQ`) | 89–95 Mbps | **92.6 Mbps** |
| 445-view 1080p (`kyEa14PrZ_U`) | **0.85 Mbps** (buffering) | **51.6 Mbps** |
| 66-view 1080p (`QKFmxG4p7bY`) | **Timeout / stall** | **66.1 Mbps** |
| 1,271-view 1080p (`hRA_IEzfypU`) | **0.73 Mbps** (buffering) | **51.4 Mbps** |
| 3,710-view 1080p (`1jJyx7yb6B4`) | **Timeout (IPv6) / 3.9 Mbps (IPv4)** | **91.1 Mbps** |
| Local AP jitter / 5 GHz TX errors | 6.5 ms stddev / 3,966 TX errors (15h) | **0.71 ms stddev / 0 new TX errors (2h)** |

## Stock hardware limits

- Rebooting `JCOW404` resets IPv4 `DNSServers` back to `1` (`DNS Proxy`) and lease time to `1h`, and `lanIPv6Config.html` saved values do not guarantee live DHCPv6 delivery.
- Neither stock router exposes SSH, Telnet, or SQM/CAKE. `JCOW404` exposes `bridgeMode.html` (`LAN 1-4`) and DMZ for a downstream OpenWrt router if you add hardware later. Standard JioFiber IPv4 WAN uses CGNAT (`10.x.x.x`).
- Sharing one SSID across both boxes without 802.11k/v/r can keep clients attached to the weaker router.
