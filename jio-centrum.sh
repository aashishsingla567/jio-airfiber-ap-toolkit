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
  status          Read-only inventory (firmware, WAN/LAN errors, IP mode, DHCP, DNS, Wi-Fi, firewall)
  set-lan-dhcp    Set DHCP pool (.30-.240), lease (24h), and DHCP DNS (default 1.1.1.1 / 1.0.0.1)
  set-wifi        Lock 5 GHz (default Ch 36 / 80MHz) and 2.4 GHz (default Ch 1 / 20MHz)
  block-quic      Idempotently add QUIC_UDP443 (UDP:443) service + Block Always firewall rule
  set-ipv4-only   Switch IP Mode to IPv4-only (IPv6Enable=0; may leave IPv6 advertisements active)
  optimize-all    Run set-lan-dhcp, set-wifi, and block-quic (IPv4 + IPv6) in safe order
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
  CENTRUM_DNS_PRIMARY   Primary DNS when mode=3 (default 1.1.1.1)
  CENTRUM_DNS_SECONDARY Secondary DNS when mode=3 (default 1.0.0.1)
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
  CENTRUM_COUNTRY="$CENTRUM_COUNTRY" \
  CENTRUM_REGION="$CENTRUM_REGION" \
  CENTRUM_5G_CHANNEL="$CENTRUM_5G_CHANNEL" \
  CENTRUM_5G_WIDTH="$CENTRUM_5G_WIDTH" \
  CENTRUM_5G_POWER="$CENTRUM_5G_POWER" \
  CENTRUM_24G_CHANNEL="$CENTRUM_24G_CHANNEL" \
  CENTRUM_24G_WIDTH="$CENTRUM_24G_WIDTH" \
  CENTRUM_24G_POWER="$CENTRUM_24G_POWER" \
  python3 - 3<&0 <<'PY'
import os, platform, re, socket, subprocess, sys, tempfile
from urllib.parse import urlencode

E = os.environ
ACTION = E["CENTRUM_ACTION"]
HOST = E["CENTRUM_HOST"]
USER = E["CENTRUM_USER"]
PASS = E.pop("CENTRUM_PASS", "")
SCHEME = E.get("CENTRUM_SCHEME", "http")
BASE = f"{SCHEME}://{HOST}"
YES = E.get("CENTRUM_YES") == "1"


def die(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def confirm(prompt):
    if YES:
        return
    print(f"{prompt} Type YES: ", end="", flush=True)
    ans = os.fdopen(3, closefd=False).readline()
    if not ans:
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
                "curl", "-q", "-k", "-fsS", "--connect-timeout", "5", "--max-time", "12",
                "-b", self.cookie, "-c", self.cookie,
                "-H", f"Referer: {BASE}/platform.cgi",
                f"{BASE}/platform.cgi?page={page}",
            ],
            text=True,
            errors="replace",
        )

    def post(self, data):
        cmd = [
            "curl", "-q", "-k", "-fsS", "-L", "--connect-timeout", "5", "--max-time", "15",
            "-b", self.cookie, "-c", self.cookie,
            "-H", f"Referer: {BASE}/platform.cgi",
            "-H", f"Origin: {BASE}",
            "-X", "POST", f"{BASE}/platform.cgi",
        ]
        cmd += ["--data-binary", "@-"]
        return subprocess.check_output(cmd, input=urlencode(data), text=True, errors="replace")

    def submit(self, page, html, fields):
        token = self.token(html)
        if not token:
            die(f"{page} has no form token. Check the session before retrying.")
        result = self.post([("thispage", page), ("token", token), *fields])
        if "loginForm" in result or "401 Unauthorized" in result or "INVALID_PARAMETERS" in result:
            die(f"{page} rejected the form. Check the session and settings.")
        return result

    def save(self, page, html, fields):
        result = self.submit(page, html, fields)
        messages = self.msgs(result)
        if not any("Operation succeeded" in msg for msg in messages):
            die(f"{page} did not confirm the save. Check status before retrying.")
        return self.get(page)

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
            ["curl", "-q", "-k", "-fsS", "--connect-timeout", "5", "--max-time", "12", "-c", self.cookie, f"{BASE}/"],
            capture_output=True,
        )
        body = self.post([
            ("thispage", "index.html"),
            ("users.username", USER),
            ("users.password", PASS),
            ("button.login.users.dashboard", "Login"),
        ])
        if re.search(r'<form\b[^>]*tf1_forcedLoginForm', body, re.I):
            die("Another router session is active. Wait for it to expire.")
        if "loginForm" in body or "401 Unauthorized" in body:
            msgs = self.msgs(body)
            die(f"Login failed on {BASE} (msgs={msgs}). Wait if rate-limited or check CENTRUM_PASS.")
        self.logged_in = True
        return body


def val_of(html, name):
    m = re.search(rf'name="{re.escape(name)}"[^>]*value="([^"]*)"|value="([^"]*)"[^>]*name="{re.escape(name)}"', html)
    return m.group(m.lastindex) if m else "?"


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
    ipv6_on = ip_mode(ipm) == "1"
    print(f"  IP Mode: {'IPv4 / IPv6 (dual-stack)' if ipv6_on else 'IPv4 only (IPv6Enable=0)'}")

    lan = c.get("lanIPv4Config.html")
    dns_mode_map = {"1": "DNS Proxy", "2": "ISP DNS", "3": "Custom DNS"}
    dm = sel_of(lan, "DNSServers")
    print(f"  LAN IPv4: {val_of(lan, 'StaticIp')} / {val_of(lan, 'NetMask')}")
    print(f"  DHCP Pool: {val_of(lan, 'dhcpStartIP')} - {val_of(lan, 'dhcpStopIP')} (lease {val_of(lan, 'dhcpLeaseTime')}h)")
    print(f"  DHCP DNS: mode={dns_mode_map.get(dm, dm)} primary={val_of(lan, 'PrimaryDns')} secondary={val_of(lan, 'SecondaryDns')}")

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
    static_ip = val_of(h, "StaticIp")
    mask = val_of(h, "NetMask")
    if not static_ip or not mask or "?" in (static_ip, mask):
        die("Cannot read the existing LAN address and mask. No DHCP settings submitted.")
    payload = [
        ("StaticIp", static_ip),
        ("NetMask", mask),
        ("dhcpMode", "1"),
        ("dhcpStartIP", start_ip),
        ("dhcpStopIP", stop_ip),
        ("DNSServers", dns_mode),
        ("dhcpLeaseTime", lease),
    ]
    if dns_mode == "3":
        payload.extend([("PrimaryDns", pri_dns), ("SecondaryDns", sec_dns)])
    saved = c.save("lanIPv4Config.html", h, [
        *payload, ("button.config.lanIPv4Config.lanIPv4Config.-1", "Save"),
    ])
    for key, expected in payload:
        if key == "dhcpMode":
            continue
        actual = sel_of(saved, key) if key == "DNSServers" else val_of(saved, key)
        if actual != expected:
            die(f"DHCP readback mismatch for {key}. Expected {expected}, got {actual}.")
    print("  Saved IPv4 pool and DNS match. Check a renewed client lease separately.")


def check_radio(html, channel, width):
    fields = dict(re.findall(r'id="(hdWlanChannel|hdWlanChannelWidth)"[^>]*value="([^"]+)"', html))
    if fields.get("hdWlanChannel") != channel or fields.get("hdWlanChannelWidth") != width:
        die(f"Radio readback does not match channel {channel} at {width} MHz. Check status.")


def cmd_set_wifi(c):
    ch5, w5, p5 = E["CENTRUM_5G_CHANNEL"], E["CENTRUM_5G_WIDTH"], E["CENTRUM_5G_POWER"]
    ch24, w24, p24 = E["CENTRUM_24G_CHANNEL"], E["CENTRUM_24G_WIDTH"], E["CENTRUM_24G_POWER"]
    country, region = E["CENTRUM_COUNTRY"], E["CENTRUM_REGION"]

    print(f"PLAN set-wifi: 5GHz Ch {ch5} ({w5}MHz, pwr {p5}) | 2.4GHz Ch {ch24} ({w24}MHz, pwr {p24})")
    confirm("Apply Wi-Fi channel locks on main router?")

    h5 = c.get("radioBasicConfig5GHz.html")
    r5 = c.save("radioBasicConfig5GHz.html", h5, [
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
    check_radio(r5, ch5, w5)

    h24 = c.get("radioBasicConfig24GHz.html")
    r24 = c.save("radioBasicConfig24GHz.html", h24, [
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
    check_radio(r24, ch24, w24)


def table_rows(html):
    return [
        re.sub(r"\s+", " ", re.sub(r"<[^>]+>", " ", row)).strip()
        for row in re.findall(r"<tr\b[^>]*>.*?</tr>", html, re.S | re.I)
    ]


def ensure_quic(c, page, add, save, fields, expected):
    def matches(html):
        rows = [row for row in table_rows(html) if "QUIC_UDP443" in row.split()]
        if rows and rows != [expected]:
            die(f"Conflicting QUIC_UDP443 entry on {page}. Check the existing row before retrying.")
        return bool(rows)

    html = c.get(page)
    if not matches(html):
        modal = c.submit(page, html, [(add, "add")])
        saved = c.save(page, modal, [("ServiceName", "QUIC_UDP443"), *fields, (save, "Save")])
        if not matches(saved):
            die(f"Missing QUIC_UDP443 entry on {page} after save.")
    print(f"  {page} configuration verified. {expected}")


def cmd_block_quic(c):
    confirm("Block outbound QUIC (UDP:443) network-wide on main router?")
    ensure_quic(c, "customServices.html", "button.add.customServices.customServices.-1",
                "button.config.customServices.customServices.-1", [
                    ("Protocol", "17"), ("PortType", "1"), ("DestinationPortStart", "443"),
                    ("DestinationPortEnd", "443"), ("MultiPort", ""),
                ], "QUIC_UDP443 UDP 443-443")
    rule = [
        ("Action", "DROP"), ("ScheduleName", "No Schedule"),
        ("SourceAddressType", "0"), ("DestinationAddressType", "0"),
    ]
    expected = "QUIC_UDP443 Block Always No Schedule ANY ANY"
    ensure_quic(c, "firewallRules.html", "button.add.firewallRules.firewallRules.-1",
                "button.config.firewallRules.firewallRules.-1", [("Status", "1"), *rule],
                "Enabled " + expected)
    ensure_quic(c, "firewallRulesIPv6.html", "button.add.firewallRules6.firewallRulesIPv6.-1",
                "button.config.firewallRulesIPv6.firewallRulesIPv6.-1", [("Direction", "Outbound"), *rule],
                "Enabled Outbound " + expected)
    print("Run verify after firewall reload to check connectivity separately.")


def ip_mode(html):
    for field in re.findall(r'<input\b[^>]+>', html, re.I):
        if 'name="IPv6Enable"' in field and re.search(r'\bchecked\b', field, re.I):
            return val_of(field, "IPv6Enable")
    die("Cannot read IPv6Enable on ipMode.html. Check the router session.")


def cmd_set_ipv4_only(c):
    h = c.get("ipMode.html")
    if ip_mode(h) == "0":
        print("IPv4-only mode is already saved.")
        return
    print("On JCOW404 this can hide IPv6 firewall controls while IPv6 advertisements continue.")
    confirm("Switch main router to IPv4-only mode?")
    saved = c.save("ipMode.html", h, [
        ("IPv6Enable", "0"), ("button.config.ipMode.ipMode.-1", "Save"),
    ])
    if ip_mode(saved) != "0":
        die("Router did not retain IPv4-only mode.")
    print("IPv4-only mode saved. Check router advertisements on a dual-stack client.")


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
    elif ACTION == "set-wifi":
        cmd_set_wifi(c)
    elif ACTION == "block-quic":
        cmd_block_quic(c)
    elif ACTION == "set-ipv4-only":
        cmd_set_ipv4_only(c)
    elif ACTION == "optimize-all":
        print("Running main-router optimization (DHCP/DNS -> Wi-Fi -> IPv4+IPv6 QUIC block)...")
        print("NOTE: Skipping set-ipv4-only by default; on JCOW404 GPON builds TR-069 still brings up IPv6 and IPv4-only locks out firewallRulesIPv6.html.")
        confirm("Apply DHCP/DNS, Wi-Fi, and QUIC block optimizations on main router?")
        E["CENTRUM_YES"] = "1"
        YES = True
        cmd_set_lan_dhcp(c)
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
  status|set-lan-dhcp|set-wifi|block-quic|set-ipv4-only|optimize-all|verify)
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
