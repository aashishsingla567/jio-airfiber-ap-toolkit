#!/usr/bin/env bash
# Jio Centrum Home Gateway (TeamF1 /platform.cgi) companion helper.
#
# Tested on: JCOW404 firmware SRCMTF1_JCOW404_R3.19.3.
# Pairs with jio-wcgi.sh (dumb JIDU6111 AP) to apply network-wide fixes
# for all LAN clients: DHCP pool protection, non-overlapping non-DFS Wi-Fi,
# Cloudflare DNS via DHCP, network-wide QUIC (UDP:443) drop, and IPv4-only mode.
#
# Usage:
#   export CENTRUM_HOST=192.168.1.1 CENTRUM_USER=admin CENTRUM_PASS='...'
#   ./jio-centrum.sh status
#   ./jio-centrum.sh optimize-all
#   ./jio-centrum.sh verify

set -euo pipefail

CENTRUM_HOST="${CENTRUM_HOST:-192.168.1.1}"
CENTRUM_USER="${CENTRUM_USER:-admin}"
CENTRUM_PASS="${CENTRUM_PASS:-}"
CENTRUM_SCHEME="${CENTRUM_SCHEME:-http}"
CENTRUM_YES="${CENTRUM_YES:-0}"

# Defaults tuned to pair with JIDU6111 AP at 192.168.1.250 (5G Ch 149/80MHz, 2.4G Ch 6/20MHz)
CENTRUM_DHCP_START="${CENTRUM_DHCP_START:-192.168.1.30}"
CENTRUM_DHCP_STOP="${CENTRUM_DHCP_STOP:-192.168.1.240}"
CENTRUM_DHCP_LEASE="${CENTRUM_DHCP_LEASE:-24}"
CENTRUM_DNS_MODE="${CENTRUM_DNS_MODE:-3}"          # 1=Proxy, 2=ISP, 3=Custom (Primary/Secondary)
CENTRUM_DNS_PRIMARY="${CENTRUM_DNS_PRIMARY:-1.1.1.1}"
CENTRUM_DNS_SECONDARY="${CENTRUM_DNS_SECONDARY:-1.0.0.1}"
CENTRUM_DNS6_MODE="${CENTRUM_DNS6_MODE:-3}"        # 1=Proxy, 2=ISP, 3=Custom (IPv6 Primary/Secondary)
CENTRUM_DNS6_PRIMARY="${CENTRUM_DNS6_PRIMARY:-2606:4700:4700::1111}"
CENTRUM_DNS6_SECONDARY="${CENTRUM_DNS6_SECONDARY:-2606:4700:4700::1001}"
CENTRUM_IPV6_DOMAIN="${CENTRUM_IPV6_DOMAIN:-home.arpa}"

CENTRUM_COUNTRY="${CENTRUM_COUNTRY:-IN}"
CENTRUM_REGION="${CENTRUM_REGION:-2}"
CENTRUM_5G_CHANNEL="${CENTRUM_5G_CHANNEL:-36}"
CENTRUM_5G_WIDTH="${CENTRUM_5G_WIDTH:-80}"
CENTRUM_5G_POWER="${CENTRUM_5G_POWER:-31}"
CENTRUM_24G_CHANNEL="${CENTRUM_24G_CHANNEL:-1}"
CENTRUM_24G_WIDTH="${CENTRUM_24G_WIDTH:-20}"
CENTRUM_24G_POWER="${CENTRUM_24G_POWER:-31}"

need() { command -v "$1" >/dev/null 2>&1 || { echo "ERROR: missing dependency: $1" >&2; exit 1; }; }

usage() {
  cat <<'EOF'
Jio Centrum (JCOW404 / TeamF1 /platform.cgi) main-router optimization helper.

Quick start:
  export CENTRUM_HOST=192.168.1.1 CENTRUM_USER=admin CENTRUM_PASS='YOUR_PASSWORD'
  ./jio-centrum.sh status
  ./jio-centrum.sh optimize-all
  ./jio-centrum.sh verify

Commands:
  status          Read-only inventory (firmware, WAN/LAN errors, IP mode, DHCP, IPv4+IPv6 DNS, Wi-Fi, firewall, DoS, Bridge)
  set-lan-dhcp    Set DHCP pool (.30-.240), lease (24h), and IPv4 DHCP DNS (default 1.1.1.1 / 1.0.0.1)
  set-lan-ipv6    Set IPv6 LAN DNS (default 2606:4700:4700::1111 / ::1001) and clean DomainName (home.arpa)
  set-wifi        Lock 5 GHz (default Ch 36 / 80MHz) and 2.4 GHz (default Ch 1 / 20MHz)
  block-quic      Idempotently add QUIC_UDP443 (UDP:443) service + Block Always firewall rule (IPv4 + IPv6)
  set-ipv4-only   Switch IP Mode to IPv4-only (IPv6Enable=0; note: triggers reboot and locks IPv6 UI pages)
  optimize-all    Run set-lan-dhcp, set-lan-ipv6, set-wifi, and block-quic (IPv4 + IPv6) in safe order
  verify          Host-side check (gateway ping/jitter, IPv4/IPv6 QUIC probes, IPv6 RA/prefix)

Environment:
  CENTRUM_HOST          Main router IP (default 192.168.1.1)
  CENTRUM_USER          Admin username (default admin)
  CENTRUM_PASS          Admin password (required for router read/write commands)
  CENTRUM_YES=1         Skip interactive YES confirmation prompts
  CENTRUM_DHCP_START    DHCP start IP (default 192.168.1.30 — reserves .2-.29 for NVRs/static gear)
  CENTRUM_DHCP_STOP     DHCP end IP (default 192.168.1.240 — reserves .241-.254 for dumb APs like .250)
  CENTRUM_DHCP_LEASE    DHCP lease hours (default 24)
  CENTRUM_DNS_MODE      1=DNS Proxy, 2=ISP DNS, 3=Custom DNS (default 3)
  CENTRUM_DNS_PRIMARY   Primary IPv4 DNS when mode=3 (default 1.1.1.1)
  CENTRUM_DNS_SECONDARY Secondary IPv4 DNS when mode=3 (default 1.0.0.1)
  CENTRUM_DNS6_MODE     IPv6 LAN DNS: 1=Proxy, 2=ISP, 3=Custom (default 3)
  CENTRUM_DNS6_PRIMARY  Primary IPv6 DNS when mode=3 (default 2606:4700:4700::1111)
  CENTRUM_DNS6_SECONDARY Secondary IPv6 DNS when mode=3 (default 2606:4700:4700::1001)
  CENTRUM_IPV6_DOMAIN   DHCPv6 LAN search domain (default home.arpa; replaces factory www.google.com)
  CENTRUM_5G_CHANNEL    5 GHz channel (default 36; pairs with AP on 149)
  CENTRUM_5G_WIDTH      5 GHz width (default 80)
  CENTRUM_24G_CHANNEL   2.4 GHz channel (default 1; pairs with AP on 6)
  CENTRUM_24G_WIDTH     2.4 GHz width (default 20)

See OPTIMIZATION.md and FIRMWARE.md for full dual-router setup notes.
EOF
}

run_py() {
  local action="$1"
  CENTRUM_ACTION="$action" \
  CENTRUM_HOST="$CENTRUM_HOST" \
  CENTRUM_USER="$CENTRUM_USER" \
  CENTRUM_PASS="$CENTRUM_PASS" \
  CENTRUM_SCHEME="$CENTRUM_SCHEME" \
  CENTRUM_YES="$CENTRUM_YES" \
  CENTRUM_DHCP_START="$CENTRUM_DHCP_START" \
  CENTRUM_DHCP_STOP="$CENTRUM_DHCP_STOP" \
  CENTRUM_DHCP_LEASE="$CENTRUM_DHCP_LEASE" \
  CENTRUM_DNS_MODE="$CENTRUM_DNS_MODE" \
  CENTRUM_DNS_PRIMARY="$CENTRUM_DNS_PRIMARY" \
  CENTRUM_DNS_SECONDARY="$CENTRUM_DNS_SECONDARY" \
  CENTRUM_DNS6_MODE="$CENTRUM_DNS6_MODE" \
  CENTRUM_DNS6_PRIMARY="$CENTRUM_DNS6_PRIMARY" \
  CENTRUM_DNS6_SECONDARY="$CENTRUM_DNS6_SECONDARY" \
  CENTRUM_IPV6_DOMAIN="$CENTRUM_IPV6_DOMAIN" \
  CENTRUM_COUNTRY="$CENTRUM_COUNTRY" \
  CENTRUM_REGION="$CENTRUM_REGION" \
  CENTRUM_5G_CHANNEL="$CENTRUM_5G_CHANNEL" \
  CENTRUM_5G_WIDTH="$CENTRUM_5G_WIDTH" \
  CENTRUM_5G_POWER="$CENTRUM_5G_POWER" \
  CENTRUM_24G_CHANNEL="$CENTRUM_24G_CHANNEL" \
  CENTRUM_24G_WIDTH="$CENTRUM_24G_WIDTH" \
  CENTRUM_24G_POWER="$CENTRUM_24G_POWER" \
  python3 - <<'PY'
import os, platform, re, socket, subprocess, sys, tempfile, time

E = os.environ
ACTION = E["CENTRUM_ACTION"]
HOST = E["CENTRUM_HOST"]
USER = E["CENTRUM_USER"]
PASS = E.get("CENTRUM_PASS", "")
SCHEME = E.get("CENTRUM_SCHEME", "http")
BASE = f"{SCHEME}://{HOST}"
YES = E.get("CENTRUM_YES") == "1"


def die(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def confirm(prompt):
    if YES:
        return
    try:
        ans = input(f"{prompt} Type YES: ")
    except EOFError:
        die("aborted (non-interactive stdin; pass CENTRUM_YES=1 to confirm)")
    if ans.strip() != "YES":
        die("aborted")


def probe_quic(target_ip="1.1.1.1", family=socket.AF_INET):
    pkt = bytearray(1200)
    pkt[0] = 0xC0
    pkt[1:5] = b"\x0a\x0a\x0a\x0a"
    pkt[5] = 8
    pkt[6:14] = b"\x01" * 8
    pkt[14] = 8
    pkt[15:23] = b"\x11" * 8
    s = socket.socket(family, socket.SOCK_DGRAM)
    s.settimeout(1.2)
    addr = (target_ip, 443) if family == socket.AF_INET else (target_ip, 443, 0, 0)
    try:
        s.sendto(pkt, addr)
        s.recvfrom(2048)
        return "OPEN"
    except socket.timeout:
        return "BLOCKED"
    except Exception as e:
        return f"ERR({e})"
    finally:
        s.close()


class CentrumClient:
    def __init__(self):
        fd, self.cookie = tempfile.mkstemp(prefix="centrum_cookie_", suffix=".txt")
        os.close(fd)
        os.chmod(self.cookie, 0o600)
        self.logged_in = False

    def close(self):
        if self.logged_in:
            try:
                self.post([
                    ("thispage", "index.html"),
                    ("button.logout.users.index", "Logout"),
                ])
            except Exception:
                pass
            self.logged_in = False
        if os.path.exists(self.cookie):
            try:
                os.remove(self.cookie)
            except OSError:
                pass

    def get(self, page):
        return subprocess.check_output(
            [
                "curl", "-k", "-sS", "--connect-timeout", "5", "--max-time", "12",
                "-b", self.cookie, "-c", self.cookie,
                "-H", f"Referer: {BASE}/platform.cgi",
                f"{BASE}/platform.cgi?page={page}",
            ],
            text=True,
            errors="replace",
        )

    def post(self, data):
        cmd = [
            "curl", "-k", "-sS", "-L", "--connect-timeout", "5", "--max-time", "15",
            "-b", self.cookie, "-c", self.cookie,
            "-H", f"Referer: {BASE}/platform.cgi",
            "-H", f"Origin: {BASE}",
            "-X", "POST", f"{BASE}/platform.cgi",
        ]
        for k, v in data:
            cmd += ["--data-urlencode", f"{k}={v}"]
        return subprocess.check_output(cmd, text=True, errors="replace")

    @staticmethod
    def token(html):
        m = re.search(r'name=["\']token["\'][^>]*value=["\']([^"\']+)["\']', html)
        if not m:
            m = re.search(r'value=["\']([^"\']+)["\'][^>]*name=["\']token["\']', html)
        return m.group(1) if m else ""

    @staticmethod
    def msgs(html):
        return [
            x.strip()
            for x in re.findall(
                r'class=["\']msg(?:Error|Info|Success)[^"\']*["\'][^>]*>\s*<p>([^<]+)',
                html,
                re.I,
            )
            if "Loading" not in x
        ]

    def login(self):
        if not PASS:
            die("Set CENTRUM_PASS before calling router commands")
        subprocess.run(
            ["curl", "-k", "-sS", "--connect-timeout", "5", "-c", self.cookie, f"{BASE}/"],
            capture_output=True,
        )
        body = self.post([
            ("thispage", "index.html"),
            ("users.username", USER),
            ("users.password", PASS),
            ("button.login.users.dashboard", "Login"),
        ])
        if "loginForm" in body or "401 Unauthorized" in body:
            msgs = self.msgs(body)
            die(f"Login failed on {BASE} (msgs={msgs}). Wait if rate-limited or check CENTRUM_PASS.")
        self.logged_in = True
        return body


def val_of(html, name):
    m = re.search(rf'name="{re.escape(name)}"[^>]*value="([^"]*)"|value="([^"]*)"[^>]*name="{re.escape(name)}"', html)
    return (m.group(1) or m.group(2)) if m else "?"


def sel_of(html, name):
    m = re.search(rf'<select[^>]+name="{re.escape(name)}"[^>]*>(.*?)</select>', html, re.S | re.I)
    if not m:
        return "?"
    opt = re.search(r'<option[^>]*SELECTED[^>]*value="([^"]*)"|<option[^>]*value="([^"]*)"[^>]*SELECTED', m.group(1), re.I)
    return (opt.group(1) or opt.group(2)) if opt else "?"


def cmd_status(c):
    print("== Jio Centrum Main Router Status ==")
    ds = c.get("deviceStatus.html")
    txt = re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", re.sub(r"<script.*?</script>|<style.*?</style>", "", ds, flags=re.S | re.I)))
    for pat, label in [
        (r"Model Name\s+(\S+)", "Model"),
        (r"Firmware Version\s+(\S+)", "Firmware"),
        (r"Uptime\s+([0-9]+\s+Days?\s+[0-9:]+)", "Uptime"),
    ]:
        m = re.search(pat, txt, re.I)
        if m:
            print(f"  {label}: {m.group(1)}")

    ipm = c.get("ipMode.html")
    ipv6_on = bool(re.search(r'CHECKED[^>]*value="1"|value="1"[^>]*CHECKED', ipm, re.I))
    print(f"  IP Mode: {'IPv4 / IPv6 (dual-stack)' if ipv6_on else 'IPv4 only (IPv6Enable=0)'}")

    lan = c.get("lanIPv4Config.html")
    dns_mode_map = {"1": "DNS Proxy", "2": "ISP DNS", "3": "Custom DNS"}
    dm = sel_of(lan, "DNSServers")
    print(f"  LAN IPv4: {val_of(lan, 'StaticIp')} / {val_of(lan, 'NetMask')}")
    print(f"  DHCP Pool: {val_of(lan, 'dhcpStartIP')} - {val_of(lan, 'dhcpStopIP')} (lease {val_of(lan, 'dhcpLeaseTime')}h)")
    print(f"  DHCP DNS (IPv4): mode={dns_mode_map.get(dm, dm)} primary={val_of(lan, 'PrimaryDns')} secondary={val_of(lan, 'SecondaryDns')}")

    if ipv6_on:
        lan6 = c.get("lanIPv6Config.html")
        dm6 = sel_of(lan6, "DNSServers")
        print(f"  DHCP DNS (IPv6): mode={dns_mode_map.get(dm6, dm6)} primary={val_of(lan6, 'PrimaryDns')} secondary={val_of(lan6, 'SecondaryDns')} domain={val_of(lan6, 'DomainName')}")

    r5 = c.get("radioBasicConfig5GHz.html")
    r24 = c.get("radioBasicConfig24GHz.html")
    d5 = dict(re.findall(r'id="(hdWlan(?:Channel|AutoChannel|ChannelWidth))"[^>]*value="([^"]+)"', r5))
    d24 = dict(re.findall(r'id="(hdWlan(?:Channel|AutoChannel|ChannelWidth))"[^>]*value="([^"]+)"', r24))
    print(f"  5 GHz Radio: configured={d5.get('hdWlanChannel','?')} active={d5.get('hdWlanAutoChannel','?')} width={d5.get('hdWlanChannelWidth','?')}MHz")
    print(f"  2.4 GHz Radio: configured={d24.get('hdWlanChannel','?')} active={d24.get('hdWlanAutoChannel','?')} width={d24.get('hdWlanChannelWidth','?')}MHz")

    fw = c.get("firewallRules.html")
    rows = [
        re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", r)).strip()
        for r in re.findall(r'<tr[^>]*class="gradeA"[^>]*>.*?</tr>', fw, re.S)
    ]
    print(f"  IPv4 Firewall Rules ({len(rows)}):")
    for row in rows:
        print(f"    - {row}")

    if ipv6_on:
        fw6 = c.get("firewallRulesIPv6.html")
        rows6 = [
            re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", r)).strip()
            for r in re.findall(r'<tr[^>]*class="gradeA"[^>]*>.*?</tr>', fw6, re.S)
        ]
        print(f"  IPv6 Firewall Rules ({len(rows6)}):")
        for row in rows6:
            print(f"    - {row}")

    dos = c.get("dosDDoSPrevention.html")
    print(
        f"  DoS/DDoS: SYN={val_of(dos, 'TcpSynFloodEnable')}({val_of(dos, 'TcpSynFlood')}) "
        f"UDP={val_of(dos, 'UdpFloodEnable')}({val_of(dos, 'UdpFlood')}) "
        f"ICMP={val_of(dos, 'IcmpEchoFloodEnable')}({val_of(dos, 'IcmpEchoFlood')})"
    )

    br = c.get("bridgeMode.html")
    print(f"  Bridge Mode: enabled={val_of(br, 'bridgeModeStatus')} port=LAN{sel_of(br, 'portNumber')}")

    st = c.get("deviceStatistics.html")
    st_txt = re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", re.sub(r"<script.*?</script>|<style.*?</style>", "", st, flags=re.S | re.I)))
    m_wan = re.search(r"WAN\s+(\d+)\s+(\d+)\s+\S+\s+\S+\s+(\d+)\s+(\d+)\s+(\d+)\s+(\d+)", st_txt)
    if m_wan:
        print(f"  WAN Counters: txPkts={m_wan.group(1)} rxPkts={m_wan.group(2)} dropTx={m_wan.group(3)} dropRx={m_wan.group(4)} errTx={m_wan.group(5)} errRx={m_wan.group(6)}")


def cmd_set_lan_dhcp(c):
    start_ip = E["CENTRUM_DHCP_START"]
    stop_ip = E["CENTRUM_DHCP_STOP"]
    lease = E["CENTRUM_DHCP_LEASE"]
    dns_mode = E["CENTRUM_DNS_MODE"]
    pri_dns = E["CENTRUM_DNS_PRIMARY"]
    sec_dns = E["CENTRUM_DNS_SECONDARY"]

    print(f"PLAN set-lan-dhcp: pool={start_ip}-{stop_ip}, lease={lease}h, dnsMode={dns_mode} ({pri_dns}, {sec_dns})")
    confirm("Apply LAN IPv4 DHCP & DNS settings?")

    h = c.get("lanIPv4Config.html")
    tok = c.token(h)
    static_ip = val_of(h, "StaticIp") or HOST
    mask = val_of(h, "NetMask") or "255.255.255.0"
    # TeamF1 rejects disabled fields with INVALID_PARAMETERS; only send Primary/Secondary when mode=3.
    payload = [
        ("thispage", "lanIPv4Config.html"),
        ("token", tok),
        ("StaticIp", static_ip),
        ("NetMask", mask),
        ("dhcpMode", "1"),
        ("dhcpStartIP", start_ip),
        ("dhcpStopIP", stop_ip),
        ("DNSServers", dns_mode),
        ("dhcpLeaseTime", lease),
        ("button.config.lanIPv4Config.lanIPv4Config.-1", "Save"),
    ]
    if dns_mode == "3":
        payload.insert(8, ("PrimaryDns", pri_dns))
        payload.insert(9, ("SecondaryDns", sec_dns))
    res = c.post(payload)
    print("  Result:", c.msgs(res))


def cmd_set_lan_ipv6(c):
    dns_mode = E["CENTRUM_DNS6_MODE"]
    pri_dns = E["CENTRUM_DNS6_PRIMARY"]
    sec_dns = E["CENTRUM_DNS6_SECONDARY"]
    domain = E["CENTRUM_IPV6_DOMAIN"]

    h = c.get("lanIPv6Config.html")
    if "Please Set IP Mode to IPv4/IPv6" in h:
        print("  SKIP set-lan-ipv6: router is in IPv4-only mode (IPv6Enable=0 locks lanIPv6Config.html).")
        return

    print(f"PLAN set-lan-ipv6: dnsMode={dns_mode} ({pri_dns}, {sec_dns}), domain={domain}")
    confirm("Apply LAN IPv6 DNS & search domain settings?")

    static_ip = val_of(h, "StaticIp")
    prefix_len = val_of(h, "PrefixLength") or "64"
    # Stateless mode (dhcpMode=1, dhcpv6Mode=1): omit disabled relayGw & dhcpLeaseTime.
    payload = [
        ("thispage", "lanIPv6Config.html"),
        ("token", c.token(h)),
        ("StaticIp", static_ip),
        ("PrefixLength", prefix_len),
        ("dhcpv6Mode", "1"),
        ("dhcpMode", "1"),
        ("DomainName", domain),
        ("DNSServers", dns_mode),
        ("prefixDelegation", "1"),
        ("button.ipv6Config.lanIPv6Config.lanIPv6Config", "Save"),
    ]
    if dns_mode == "3":
        payload.insert(8, ("PrimaryDns", pri_dns))
        payload.insert(9, ("SecondaryDns", sec_dns))
    res = c.post(payload)
    print("  Result:", c.msgs(res))


def cmd_set_wifi(c):
    ch5, w5, p5 = E["CENTRUM_5G_CHANNEL"], E["CENTRUM_5G_WIDTH"], E["CENTRUM_5G_POWER"]
    ch24, w24, p24 = E["CENTRUM_24G_CHANNEL"], E["CENTRUM_24G_WIDTH"], E["CENTRUM_24G_POWER"]
    country, region = E["CENTRUM_COUNTRY"], E["CENTRUM_REGION"]

    print(f"PLAN set-wifi: 5GHz Ch {ch5} ({w5}MHz, pwr {p5}) | 2.4GHz Ch {ch24} ({w24}MHz, pwr {p24})")
    confirm("Apply Wi-Fi channel locks on main router?")

    h5 = c.get("radioBasicConfig5GHz.html")
    r5 = c.post([
        ("thispage", "radioBasicConfig5GHz.html"),
        ("token", c.token(h5)),
        ("REGION", region),
        ("dot11GlobalConfig.country", country),
        ("band", "a"),
        ("opMode", "983041"),
        ("chanWidth", w5),
        ("contSideBand", "Upper"),
        ("configuredChannel", ch5),
        ("txPower", p5),
        ("txRate", "0"),
        ("button.config.radioBasicConfig5GHz.radioBasicConfig5GHz.-1", "Save"),
    ])
    print("  5 GHz Result:", c.msgs(r5))

    h24 = c.get("radioBasicConfig24GHz.html")
    r24 = c.post([
        ("thispage", "radioBasicConfig24GHz.html"),
        ("token", c.token(h24)),
        ("REGION", region),
        ("dot11GlobalConfig.country", country),
        ("band", "b"),
        ("opMode", "131072"),
        ("chanWidth", w24),
        ("contSideBand", "Upper"),
        ("configuredChannel", ch24),
        ("txPower", p24),
        ("txRate", "0"),
        ("button.config.radioBasicConfig24GHz.radioBasicConfig24GHz.-1", "Save"),
    ])
    print("  2.4 GHz Result:", c.msgs(r24))


def cmd_block_quic(c):
    print("PLAN block-quic: add QUIC_UDP443 (UDP:443) service + Block Always rule on IPv4 & IPv6 firewalls")
    confirm("Block outbound QUIC (UDP:443) network-wide on main router?")

    cs_pg = c.get("customServices.html")
    if "QUIC_UDP443" not in cs_pg:
        modal = c.post([
            ("thispage", "customServices.html"),
            ("button.add.customServices.customServices.-1", "add"),
        ])
        r1 = c.post([
            ("thispage", "customServices.html"),
            ("token", c.token(modal)),
            ("ServiceName", "QUIC_UDP443"),
            ("Protocol", "17"),
            ("PortType", "1"),
            ("DestinationPortStart", "443"),
            ("DestinationPortEnd", "443"),
            ("MultiPort", ""),
            ("button.config.customServices.customServices.-1", "Save"),
        ])
        print("  CustomService QUIC_UDP443:", c.msgs(r1))
    else:
        print("  CustomService QUIC_UDP443: already present")

    fw_pg = c.get("firewallRules.html")
    if "QUIC_UDP443" not in fw_pg:
        fw_modal = c.post([
            ("thispage", "firewallRules.html"),
            ("button.add.firewallRules.firewallRules.-1", "add"),
        ])
        # Omit disabled SourceAddressStart/End & DestinationAddressStart/End when type=0 (Any).
        r2 = c.post([
            ("thispage", "firewallRules.html"),
            ("token", c.token(fw_modal)),
            ("Status", "1"),
            ("ServiceName", "QUIC_UDP443"),
            ("Action", "DROP"),
            ("ScheduleName", "No Schedule"),
            ("SourceAddressType", "0"),
            ("DestinationAddressType", "0"),
            ("button.config.firewallRules.firewallRules.-1", "Save"),
        ])
        print("  IPv4 FirewallRule QUIC_UDP443 DROP:", c.msgs(r2))
    else:
        print("  IPv4 FirewallRule QUIC_UDP443: already present")

    fw6_pg = c.get("firewallRulesIPv6.html")
    if "QUIC_UDP443" not in fw6_pg:
        fw6_modal = c.post([
            ("thispage", "firewallRulesIPv6.html"),
            ("button.add.firewallRules6.firewallRulesIPv6.-1", "add"),
        ])
        r3 = c.post([
            ("thispage", "firewallRulesIPv6.html"),
            ("token", c.token(fw6_modal)),
            ("Direction", "Outbound"),
            ("ServiceName", "QUIC_UDP443"),
            ("Action", "DROP"),
            ("ScheduleName", "No Schedule"),
            ("SourceAddressType", "0"),
            ("DestinationAddressType", "0"),
            ("button.config.firewallRulesIPv6.firewallRulesIPv6.-1", "Save"),
        ])
        print("  IPv6 FirewallRule QUIC_UDP443 Outbound DROP:", c.msgs(r3))
    else:
        print("  IPv6 FirewallRule QUIC_UDP443: already present")

    print("  Waiting 5s for iptables reload, probing IPv4 & IPv6 UDP:443...")
    time.sleep(5)
    print(f"  Live IPv4 UDP:443 probe: {probe_quic('1.1.1.1', socket.AF_INET)} (JCOW404 can take up to ~15s to apply)")
    print(f"  Live IPv6 UDP:443 probe: {probe_quic('2606:4700:4700::1111', socket.AF_INET6)}")


def cmd_set_ipv4_only(c):
    h = c.get("ipMode.html")
    if re.search(r'CHECKED[^>]*value="0"|value="0"[^>]*CHECKED', h, re.I):
        print("IP Mode is already IPv4-only (IPv6Enable=0).")
        print("NOTE: If `ndp -pn` still shows a global 2405: prefix, power-cycle the main router once so radvd stops.")
        return
    print("PLAN set-ipv4-only: set IPv6Enable=0 on ipMode.html (stops Jio IPv6 GGC routing & neutralizes dumb AP RAs)")
    confirm("Switch main router to IPv4-only mode?")
    r = c.post([
        ("thispage", "ipMode.html"),
        ("token", c.token(h)),
        ("IPv6Enable", "0"),
        ("button.config.ipMode.ipMode.-1", "Save"),
    ])
    print("  IP Mode Result:", c.msgs(r) or ["submitted"])
    print("  IMPORTANT: Power-cycle / reboot the main router once so radvd stops advertising the old IPv6 prefix.")


def cmd_verify():
    print("== Host-Side Network Verification ==")
    ping_cmd = ["ping", "-c", "5", "-i", "0.2", HOST]
    p1 = subprocess.run(ping_cmd, capture_output=True, text=True)
    for l in p1.stdout.splitlines()[-2:]:
        print(f"  Gateway ({HOST}): {l}")
    p2 = subprocess.run(["ping", "-c", "5", "-i", "0.2", "1.1.1.1"], capture_output=True, text=True)
    for l in p2.stdout.splitlines()[-2:]:
        print(f"  Internet (1.1.1.1): {l}")
    print(f"  Outbound QUIC IPv4 (UDP:443): {probe_quic('1.1.1.1', socket.AF_INET)}")
    print(f"  Outbound QUIC IPv6 (UDP:443): {probe_quic('2606:4700:4700::1111', socket.AF_INET6)}")

    if platform.system() == "Darwin":
        ndp_r = subprocess.run(["ndp", "-rn"], capture_output=True, text=True)
        en_r = [l.strip() for l in ndp_r.stdout.splitlines() if "if=en" in l]
        print(f"  IPv6 default routers on en* ({len(en_r)}):")
        for l in en_r:
            print(f"    {l}")
        ndp_p = subprocess.run(["ndp", "-pn"], capture_output=True, text=True)
        pfx = [l.strip() for l in ndp_p.stdout.splitlines() if re.match(r"^[23][0-9a-f]{3}:", l.strip(), re.I)]
        if pfx:
            print(f"  Global IPv6 prefixes on LAN: {', '.join(pfx)}")
            print("    NOTE: Reboot main router if IPv4-only was already saved so radvd stops advertising this prefix.")
        else:
            print("  Global IPv6 prefixes on LAN: none (clean IPv4-only LAN)")

    if PASS:
        print()
        c = CentrumClient()
        try:
            c.login()
            cmd_status(c)
        finally:
            c.close()


if ACTION == "verify":
    cmd_verify()
    sys.exit(0)

c = CentrumClient()
try:
    c.login()
    if ACTION == "status":
        cmd_status(c)
    elif ACTION == "set-lan-dhcp":
        cmd_set_lan_dhcp(c)
    elif ACTION == "set-lan-ipv6":
        cmd_set_lan_ipv6(c)
    elif ACTION == "set-wifi":
        cmd_set_wifi(c)
    elif ACTION == "block-quic":
        cmd_block_quic(c)
    elif ACTION == "set-ipv4-only":
        cmd_set_ipv4_only(c)
    elif ACTION == "optimize-all":
        print("Running main-router optimization (IPv4 DHCP/DNS -> IPv6 DNS/domain -> Wi-Fi -> IPv4+IPv6 QUIC block)...")
        print("NOTE: Skipping set-ipv4-only by default; on JCOW404 GPON builds TR-069 still brings up IPv6 and IPv4-only locks out IPv6 config/firewall pages.")
        confirm("Apply IPv4+IPv6 DHCP/DNS, Wi-Fi, and QUIC block optimizations on main router?")
        E["CENTRUM_YES"] = "1"
        YES = True
        cmd_set_lan_dhcp(c)
        cmd_set_lan_ipv6(c)
        cmd_set_wifi(c)
        cmd_block_quic(c)
        print("\n== Post-Apply Readback ==")
        cmd_status(c)
    else:
        die(f"unknown action: {ACTION}")
finally:
    c.close()
PY
}

need curl
need python3

cmd="${1:-}"
case "$cmd" in
  status|set-lan-dhcp|set-lan-ipv6|set-wifi|block-quic|set-ipv4-only|optimize-all|verify)
    run_py "$cmd"
    ;;
  ""|-h|--help|help)
    usage
    ;;
  *)
    echo "ERROR: unknown command: $cmd" >&2
    usage >&2
    exit 1
    ;;
esac
