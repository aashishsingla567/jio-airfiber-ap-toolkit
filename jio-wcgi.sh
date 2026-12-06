#!/usr/bin/env bash
# Jio AirFiber / JioWRT JSON-RPC helper (offline-friendly)
#
# Happy path:
#   export JIO_HOST=192.168.1.1 JIO_USER=admin JIO_PASS='...' JIO_SCHEME=https
#   ./jio-wcgi.sh doctor
#   ./jio-wcgi.sh find-free-ip            # pick an unused high IP (e.g. 192.168.1.250)
#   ./jio-wcgi.sh disable-dhcp
#   JIO_LAN_IP=192.168.1.250 ./jio-wcgi.sh set-lan-ip
#   export JIO_HOST=192.168.1.250
#   JIO_WIFI_5G_CHANNEL=149 ./jio-wcgi.sh set-wifi-channel
#   ./jio-wcgi.sh verify
#
# Outputs: out/<timestamp>/  (gitignored — do not publish)

set -euo pipefail

JIO_HOST="${JIO_HOST:-192.168.1.1}"
JIO_USER="${JIO_USER:-admin}"
JIO_PASS="${JIO_PASS:-}"
JIO_SCHEME="${JIO_SCHEME:-}"          # auto if empty: try https then http
JIO_INSECURE="${JIO_INSECURE:-1}"
JIO_TOKEN="${JIO_TOKEN:-}"
JIO_FORCE="${JIO_FORCE:-0}"

ROOT="$(cd "$(dirname "$0")" && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${JIO_OUT:-$ROOT/out/$STAMP}"
mkdir -p "$OUT"

# logs go to stderr + run.log — never stdout (stdout is for JSON)
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$OUT/run.log" >&2; }
die() { log "ERROR: $*"; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "missing dependency: $1"; }

curl_base() {
  local args=(curl -g -sS --connect-timeout 5 --max-time 60)
  if [[ "$JIO_INSECURE" == "1" ]]; then
    args+=(-k)
  fi
  printf '%s\0' "${args[@]}"
}

format_host_for_url() {
  local h="$1"
  if [[ "$h" == *:* && "$h" != \[*\] ]]; then
    printf '[%s]' "$h"
  else
    printf '%s' "$h"
  fi
}

resolve_url() {
  if [[ -n "${JIO_URL:-}" ]]; then
    printf '%s' "$JIO_URL"
    return
  fi
  local host_part
  host_part="$(format_host_for_url "$JIO_HOST")"
  if [[ -n "$JIO_SCHEME" ]]; then
    printf '%s://%s/WCGI' "$JIO_SCHEME" "$host_part"
    return
  fi
  # auto-detect
  local scheme code
  for scheme in https http; do
    code="$(curl -g -sS -k --connect-timeout 3 --max-time 5 -o /dev/null -w '%{http_code}' \
      -X POST "${scheme}://${host_part}/WCGI" \
      -H 'Content-Type: application/json' \
      -d '{"jsonrpc":"2.0","method":"preLogin","params":{},"id":"0"}' 2>/dev/null || true)"
    if [[ "$code" != "000" && -n "$code" ]]; then
      log "Auto-detected ${scheme}://${host_part}/WCGI (HTTP $code)"
      printf '%s://%s/WCGI' "$scheme" "$host_part"
      return
    fi
  done
  die "Cannot reach $JIO_HOST on https/http /WCGI. Run: ./jio-wcgi.sh doctor"
}

URL=""
ensure_url() {
  if [[ -z "$URL" ]]; then
    URL="$(resolve_url)"
    printf '%s\n' "$URL" > "$OUT/url.txt"
  fi
}

# NOTE: never use ${var:-{}} — bash truncates at the first } and leaves a literal }
json_params() {
  if [[ $# -ge 1 && -n "${1}" ]]; then
    printf '%s' "$1"
  else
    printf '{}'
  fi
}

# All RPC goes through Python so JSON quoting cannot break
rpc() {
  local method="$1"
  local params
  params="$(json_params "${2-}")"
  ensure_url

  local req_file res_file http_file
  req_file="$OUT/req-${method}-$$.json"
  res_file="$OUT/res-${method}-$$.json"
  http_file="$OUT/res-${method}-$$.http"

  JIO_URL="$URL" JIO_TOKEN="$JIO_TOKEN" JIO_INSECURE="$JIO_INSECURE" \
  python3 - "$method" "$params" "$req_file" "$res_file" "$http_file" <<'PY'
import json, os, subprocess, sys

method, params_s, req_file, res_file, http_file = sys.argv[1:6]
try:
    params = json.loads(params_s)
except Exception as e:
    print(f"BAD PARAMS JSON: {e}: {params_s!r}", file=sys.stderr)
    sys.exit(2)

body = {
    "jsonrpc": "2.0",
    "method": method,
    "params": params,
    "id": "1",
}
open(req_file, "w").write(json.dumps(body))

url = os.environ["JIO_URL"]
token = os.environ.get("JIO_TOKEN") or ""
insecure = os.environ.get("JIO_INSECURE", "1") == "1"

cmd = ["curl", "-g", "-sS", "--connect-timeout", "5", "--max-time", "60",
       "-o", res_file, "-w", "%{http_code}",
       "-X", "POST", url,
       "-H", "Content-Type: application/json",
       "-H", "Accept: application/json, text/plain, */*",
       "-H", "Cache-Control: no-cache",
       "--data-binary", f"@{req_file}"]
if insecure:
    cmd.insert(1, "-k")
if token:
    cmd.extend(["-H", f"Authorization: Bearer {token}"])

p = subprocess.run(cmd, capture_output=True, text=True)
open(http_file, "w").write(p.stdout.strip() or "000")
if p.returncode != 0 and not p.stdout.strip():
    err = (p.stderr or "").strip()
    open(res_file, "w").write(json.dumps({
        "status": "CURL_ERROR",
        "message": err,
        "returncode": p.returncode,
    }))
    print(open(res_file).read())
    sys.exit(0)

raw = open(res_file, "rb").read()
http = (p.stdout or "").strip() or "000"
try:
    text = raw.decode("utf-8", errors="replace").strip()
    if not text:
        data = {"status": "EMPTY", "message": f"HTTP {http} empty body"}
    else:
        data = json.loads(text)
except Exception as e:
    data = {
        "status": "NON_JSON",
        "message": f"HTTP {http}: {e}",
        "raw": raw[:500].decode("utf-8", errors="replace"),
    }
    open(res_file, "w").write(json.dumps(data, indent=2))

# unwrap jsonrpc result if present
if isinstance(data, dict) and "result" in data and isinstance(data["result"], dict):
    data = data["result"]

open(res_file, "w").write(json.dumps(data, indent=2, ensure_ascii=False))
# also stable named copy
print(json.dumps(data, ensure_ascii=False))
PY
}

rpc_save() {
  local method="$1"
  local params
  params="$(json_params "${2-}")"
  local dest="$3"
  local data
  data="$(rpc "$method" "$params")"
  printf '%s\n' "$data" > "$dest"
  # pretty already from python; keep a named copy
  cp "$dest" "$OUT/${method}.json" 2>/dev/null || true
  printf '%s\n' "$data"
}

status_of() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("status",""))' "$1" 2>/dev/null || true
}

token_of() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(((d.get("results") or {}).get("token") or ""))' "$1" 2>/dev/null || true
}

login() {
  if [[ -n "$JIO_TOKEN" ]]; then
    log "Using existing JIO_TOKEN (len=${#JIO_TOKEN})"
    printf '%s' "$JIO_TOKEN" > "$OUT/token.txt"
    ensure_url
    return 0
  fi
  [[ -n "$JIO_PASS" ]] || die "Set JIO_PASS"

  ensure_url
  log "URL=$URL"
  log "preLogin..."
  rpc_save preLogin '{}' "$OUT/preLogin.json" >/dev/null || true

  log "login as ${JIO_USER}@${URL}..."
  local login_params
  login_params="$(python3 -c 'import json,sys; print(json.dumps({"username":sys.argv[1],"password":sys.argv[2]}))' "$JIO_USER" "$JIO_PASS")"
  rpc_save login "$login_params" "$OUT/login.json" >/dev/null

  JIO_TOKEN="$(token_of "$OUT/login.json")"
  if [[ -z "$JIO_TOKEN" ]]; then
    log "Login failed. login.json:"
    cat "$OUT/login.json" >&2 || true
    log "Request was:"
    ls -t "$OUT"/req-login-*.json 2>/dev/null | head -1 | xargs cat >&2 || true
    die "no token — see $OUT/login.json and doctor"
  fi
  printf '%s' "$JIO_TOKEN" > "$OUT/token.txt"
  log "Login OK (token len=${#JIO_TOKEN})"

  local pl
  pl="$(python3 -c 'import json,sys; print(json.dumps({"authHeader":"Bearer "+sys.argv[1]}))' "$JIO_TOKEN")"
  rpc_save postLogin "$pl" "$OUT/postLogin.json" >/dev/null || true
}

summarize_file() {
  local file="$1" name="$2"
  python3 - "$file" "$name" <<'PY' >> "$OUT/SUMMARY.txt"
import json,sys
path,name=sys.argv[1],sys.argv[2]
print(f"## {name}")
try:
  d=json.load(open(path))
except Exception as e:
  print(f"parse_error: {e}\n"); raise SystemExit
print(f"status: {d.get('status')}")
if d.get("message"): print(f"message: {d.get('message')}")
r=d.get("results")
if isinstance(r, dict):
  for k in sorted(r):
    v=r[k]
    s=json.dumps(v, ensure_ascii=False) if isinstance(v,(dict,list)) else str(v)
    print(f"  {k}: {s[:300]}")
elif r is not None:
  print(f"results: {json.dumps(r, ensure_ascii=False)[:500]}")
print()
PY
}

doctor() {
  need curl
  need python3
  local report="$OUT/doctor.txt"
  {
    echo "stamp=$STAMP"
    echo "host=$JIO_HOST"
    echo "user=$JIO_USER"
    echo
    echo "== ping =="
    ping -c 2 -W 1000 "$JIO_HOST" 2>&1 || true
    echo
    echo "== port scan common =="
    for port in 80 443 8080 8443; do
      if command -v nc >/dev/null 2>&1; then
        if nc -z -G 2 "$JIO_HOST" "$port" 2>/dev/null; then
          echo "port $port: OPEN"
        else
          echo "port $port: closed/filtered"
        fi
      else
        code="$(curl -k -sS --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' \
          "https://$JIO_HOST:$port/" 2>/dev/null || true)"
        echo "port $port https probe http_code=${code:-000}"
        code="$(curl -sS --connect-timeout 2 --max-time 3 -o /dev/null -w '%{http_code}' \
          "http://$JIO_HOST:$port/" 2>/dev/null || true)"
        echo "port $port http  probe http_code=${code:-000}"
      fi
    done
    echo
    echo "== GET UI root =="
    local host_part
    host_part="$(format_host_for_url "$JIO_HOST")"
    for scheme in https http; do
      echo "-- $scheme://$host_part/ --"
      curl -g -k -sS --connect-timeout 3 --max-time 5 -D - -o "$OUT/doctor-root-$scheme.body" \
        -w "http_code=%{http_code}\n" "$scheme://$host_part/" 2>&1 | head -40 || true
      echo "body_head:"
      head -c 200 "$OUT/doctor-root-$scheme.body" 2>/dev/null; echo
      echo
    done
    echo "== POST /WCGI preLogin =="
    for scheme in https http; do
      echo "-- $scheme://$host_part/WCGI --"
      curl -g -k -sS --connect-timeout 3 --max-time 8 \
        -o "$OUT/doctor-prelogin-$scheme.json" -w "http_code=%{http_code}\n" \
        -X POST "$scheme://$host_part/WCGI" \
        -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","method":"preLogin","params":{},"id":"1"}' 2>&1 || true
      echo "body:"
      cat "$OUT/doctor-prelogin-$scheme.json" 2>/dev/null; echo
      echo
    done
  } | tee "$report"
  log "Wrote $report — paste this back"
}

dump() {
  login
  local methods=(
    getSystemInformation
    getSessionStatus
    getBridgeMode
    getLanIpv4Configuration
    getLanInformation
    getLanStatus
    getWanStatus
    getWanIpv4Configuration
    getUpnpConfiguration
    getDefaultPolicy
    getVpnPassthroughStatus
    getDropInvalidConnectionsStatus
    getWirelessConfiguration
    getAccessPoints
    getWiFiConfigurationStatus
    getWebManagement
    getApplicationsStatus
    getSecurityStatus
    supportGetDeviceDeployMode
  )

  {
    echo "host=$JIO_HOST"
    echo "user=$JIO_USER"
    echo "url=$URL"
    echo "stamp=$STAMP"
    echo
  } > "$OUT/SUMMARY.txt"

  for m in "${methods[@]}"; do
    log "dump $m"
    rpc_save "$m" '{}' "$OUT/${m}.json" >/dev/null || true
    summarize_file "$OUT/${m}.json" "$m"
  done

  log "Wrote $OUT/SUMMARY.txt"
  log "Bring back this folder: $OUT"
  echo "===== SUMMARY =====" >&2
  cat "$OUT/SUMMARY.txt" >&2
}

probe() {
  login
  local methods=(
    getAccessPoints
    getAdvanced24RadioParams
    getAdvanced5RadioParams
    getBasic24RadioParams
    getBasic5RadioParams
    getWpsConfiguration
    getWebManagement
    getDmzIpv4Host
    supportGetDeviceDeployMode
  )
  : > "$OUT/PROBE.txt"
  for m in "${methods[@]}"; do
    log "probe $m"
    rpc_save "$m" '{}' "$OUT/probe-${m}.json" >/dev/null || true
    python3 - "$OUT/probe-${m}.json" "$m" <<'PY' >> "$OUT/PROBE.txt"
import json,sys
d=json.load(open(sys.argv[1])); name=sys.argv[2]
r=d.get("results")
keys=list(r.keys()) if isinstance(r, dict) else type(r).__name__
print(f"{name}: status={d.get('status')} message={d.get('message')} keys={keys}")
PY
  done
  log "Wrote $OUT/PROBE.txt"
  cat "$OUT/PROBE.txt" >&2
}

# Round 2: specifically chase bridge/NAT/AP feasibility after dump
probe_bridge() {
  login
  local report="$OUT/BRIDGE_PROBE.txt"
  : > "$report"

  {
    echo "stamp=$STAMP url=$URL"
    echo
    echo "== known status =="
  } >> "$report"

  rpc_save getApplicationsStatus '{}' "$OUT/bp-getApplicationsStatus.json" >/dev/null || true
  rpc_save getWanStatus '{}' "$OUT/bp-getWanStatus.json" >/dev/null || true
  rpc_save getLanIpv4Configuration '{}' "$OUT/bp-getLanIpv4Configuration.json" >/dev/null || true

  python3 - "$OUT" <<'PY' >> "$report"
import json,sys,os
out=sys.argv[1]
def load(n):
  return json.load(open(os.path.join(out,n)))
app=load("bp-getApplicationsStatus.json")
wan=load("bp-getWanStatus.json")
lan=load("bp-getLanIpv4Configuration.json")
print("applications.bridgeMode:", (app.get("results") or {}).get("bridgeMode"))
print("applications.upnp:", (app.get("results") or {}).get("upnp"))
print("wan.ipv4NatStatus:", (wan.get("results") or {}).get("ipv4NatStatus"))
print("wan.ipv4Nat:", (wan.get("results") or {}).get("ipv4Nat"))
print("wan.wan4State:", (wan.get("results") or {}).get("wan4State"))
print("lan.dhcpMode:", (lan.get("results") or {}).get("dhcpMode"))
print("lan.ipv4Address:", (lan.get("results") or {}).get("ipv4Address"))
print()
PY

  echo "== method probes ==" >> "$report"
  echo "(includes setBridgeMode true attempts — may change device state)" >> "$report"
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == \#* ]] && continue
    local method params dest
    method="${line%%|*}"
    params="${line#*|}"
    dest="$OUT/bp-${method}-$(printf '%s' "$params" | python3 -c 'import sys,hashlib; print(hashlib.md5(sys.stdin.buffer.read()).hexdigest()[:8])').json"
    log "bridge-probe $method $params"
    rpc_save "$method" "$params" "$dest" >/dev/null || true
    python3 - "$dest" "$method" "$params" <<'PY' >> "$report"
import json,sys
d=json.load(open(sys.argv[1]))
print(f"{sys.argv[2]} params={sys.argv[3]}")
print(f"  status={d.get('status')} message={d.get('message')}")
if isinstance(d.get("results"), dict):
  print(f"  results={json.dumps(d.get('results'), ensure_ascii=False)[:400]}")
elif d.get("results") is not None:
  print(f"  results={json.dumps(d.get('results'), ensure_ascii=False)[:400]}")
print()
PY
  done <<'CASES'
getBridgeMode|{}
getBridgeMode|{"bridgeModeStatus":false}
setBridgeMode|{"bridgeModeStatus":false}
setBridgeMode|{"bridgeModeStatus":true}
setBridgeMode|{"bridgeModeStatus":true,"port":"eth0","vlanId":"1"}
setBridgeMode|{"bridgeModeStatus":true,"port":"eth1","vlanId":"1"}
setBridgeMode|{"bridgeModeStatus":true,"port":"br-lan","vlanId":"1"}
setBridgeMode|{"bridgeModeStatus":true,"port":"LAN","vlanId":"1"}
getUpnpConfiguration|{}
setUpnpConfiguration|{"upnpStatus":false}
getDropInvalidConnectionsStatus|{}
getWebManagement|{}
getWiFiConfigurationStatus|{}
getRoutingMode|{}
setRoutingMode|{"routingMode":"bridge"}
setRoutingMode|{"mode":"bridge"}
setIpMode|{"ipMode":"bridge"}
supportGetDeviceDeployMode|{}
CASES

  # Re-check applications status after set attempts
  echo "== after set attempts ==" >> "$report"
  rpc_save getApplicationsStatus '{}' "$OUT/bp-getApplicationsStatus-after.json" >/dev/null || true
  rpc_save getWanStatus '{}' "$OUT/bp-getWanStatus-after.json" >/dev/null || true
  python3 - "$OUT" <<'PY' >> "$report"
import json,sys,os
out=sys.argv[1]
app=json.load(open(os.path.join(out,"bp-getApplicationsStatus-after.json")))
wan=json.load(open(os.path.join(out,"bp-getWanStatus-after.json")))
print("applications.bridgeMode:", (app.get("results") or {}).get("bridgeMode"))
print("wan.ipv4NatStatus:", (wan.get("results") or {}).get("ipv4NatStatus"))
print("wan.wan4State:", (wan.get("results") or {}).get("wan4State"))
PY

  log "Wrote $report — paste this back"
  cat "$report" >&2
}

# Preflight check to avoid IPv4 LAN collisions (e.g. an NVR or DHCP client already owning 192.168.1.2).
check_lan_ip_free() {
  local target_ip="$1"
  local current_ip="${2:-}"
  local ap_mac="${3:-}"
  if [[ -n "$current_ip" && "$target_ip" == "$current_ip" ]]; then
    return 0
  fi
  python3 - "$target_ip" "$ap_mac" <<'PY'
import platform, re, socket, subprocess, sys

target_ip = sys.argv[1]
ap_mac = (sys.argv[2] or "").strip().lower()

def norm_mac(m):
    parts = [p.zfill(2) for p in re.split(r"[:-]", m.strip().lower()) if p]
    return ":".join(parts) if len(parts) == 6 else m.strip().lower()

ap_mac_n = norm_mac(ap_mac) if ap_mac else ""

# 1. Ping probe (1s timeout, OS-aware)
ping_cmd = ["ping", "-c", "1"]
if platform.system() == "Darwin":
    ping_cmd += ["-t", "1", target_ip]
else:
    ping_cmd += ["-W", "1", target_ip]
ping_res = subprocess.run(ping_cmd, capture_output=True, text=True)
ping_ok = (ping_res.returncode == 0)

# 2. ARP / neighbor table check
mac_seen = ""
if platform.system() == "Darwin":
    arp = subprocess.run(["arp", "-n", target_ip], capture_output=True, text=True)
    m = re.search(r"at\s+([0-9a-f:]+)\s+on\s+", arp.stdout, re.I)
    if m and m.group(1).lower() != "incomplete":
        mac_seen = norm_mac(m.group(1))
else:
    ipn = subprocess.run(["ip", "neigh", "show", target_ip], capture_output=True, text=True)
    m = re.search(r"lladdr\s+([0-9a-f:]+)", ipn.stdout, re.I)
    if m:
        mac_seen = norm_mac(m.group(1))

# 3. Quick TCP probe on common web ports
port_open = None
for port in (80, 443):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(0.8)
    try:
        if s.connect_ex((target_ip, port)) == 0:
            port_open = port
            break
    finally:
        s.close()

conflict = False
reasons = []
if mac_seen and (not ap_mac_n or mac_seen != ap_mac_n):
    conflict = True
    reasons.append(f"ARP owned by MAC {mac_seen}")
if ping_ok and (not mac_seen or not ap_mac_n or mac_seen != ap_mac_n):
    conflict = True
    reasons.append("responds to ICMP ping")
if port_open is not None and (not mac_seen or not ap_mac_n or mac_seen != ap_mac_n):
    conflict = True
    reasons.append(f"TCP port {port_open} open")

if conflict:
    print("CONFLICT: " + "; ".join(reasons), file=sys.stderr)
    sys.exit(1)
print(f"OK: {target_ip} appears unused on LAN", file=sys.stderr)
PY
}

find_free_ip() {
  local prefix="${JIO_SUBNET:-}"
  if [[ -z "$prefix" ]]; then
    if [[ "$JIO_HOST" =~ ^([0-9]+\.[0-9]+\.[0-9]+)\.[0-9]+$ ]]; then
      prefix="${BASH_REMATCH[1]}"
    else
      prefix="192.168.1"
    fi
  fi
  log "Scanning ${prefix}.250 down to ${prefix}.230 for unused static AP IPs..."
  python3 - "$prefix" <<'PY'
import concurrent.futures, platform, re, subprocess, sys

prefix = sys.argv[1]
candidates = [f"{prefix}.{i}" for i in range(250, 229, -1)]
is_darwin = (platform.system() == "Darwin")

def is_free(ip):
    cmd = ["ping", "-c", "1", "-t" if is_darwin else "-W", "1", ip]
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode == 0:
        return (ip, False, "ping")
    if is_darwin:
        arp = subprocess.run(["arp", "-n", ip], capture_output=True, text=True)
        m = re.search(r"at\s+([0-9a-f:]+)\s+on\s+", arp.stdout, re.I)
        if m and m.group(1).lower() != "incomplete":
            return (ip, False, f"arp:{m.group(1)}")
    else:
        ipn = subprocess.run(["ip", "neigh", "show", ip], capture_output=True, text=True)
        m = re.search(r"lladdr\s+([0-9a-f:]+)", ipn.stdout, re.I)
        if m:
            return (ip, False, f"neigh:{m.group(1)}")
    return (ip, True, "free")

with concurrent.futures.ThreadPoolExecutor(max_workers=12) as ex:
    results = list(ex.map(is_free, candidates))

free_ips = [ip for ip, ok, _ in results if ok]
used = [(ip, why) for ip, ok, why in results if not ok]
if used:
    print("In-use in .230-.250:", ", ".join(f"{ip}({why})" for ip, why in used), file=sys.stderr)
if not free_ips:
    print("No free IPs found in .230-.250", file=sys.stderr)
    sys.exit(1)
print("Free static AP IP candidates (recommended first):", ", ".join(free_ips[:5]), file=sys.stderr)
print(free_ips[0])
PY
}

# Safe path for this firmware: bridge RPCs are 400-dead.
# Disable DHCP only; keep current LAN IP unless JIO_LAN_IP is set.
disable_dhcp() {
  login
  rpc_save getLanIpv4Configuration '{}' "$OUT/getLanIpv4Configuration.json" >/dev/null
  rpc_save getLanStatus '{}' "$OUT/getLanStatus-before.json" >/dev/null

  if [[ -n "${JIO_LAN_IP:-}" ]]; then
    local cur_ip ap_mac
    cur_ip="$(python3 -c 'import json,sys; print(((json.load(open(sys.argv[1])).get("results") or {}).get("ipv4Address") or ""))' "$OUT/getLanIpv4Configuration.json")"
    ap_mac="$(python3 -c 'import json,sys; print(((json.load(open(sys.argv[1])).get("results") or {}).get("macAddress") or ""))' "$OUT/getLanStatus-before.json")"
    if ! check_lan_ip_free "$JIO_LAN_IP" "$cur_ip" "$ap_mac"; then
      [[ "$JIO_FORCE" == "1" ]] || die "Target JIO_LAN_IP=$JIO_LAN_IP is already in use on the LAN! Pick a free IP (./jio-wcgi.sh find-free-ip) or set JIO_FORCE=1."
      log "WARNING: JIO_FORCE=1 set; proceeding despite conflict on $JIO_LAN_IP"
    fi
  fi

  python3 - "$OUT/getLanIpv4Configuration.json" <<'PY' | tee "$OUT/disable-dhcp-plan.txt" >&2
import json,sys,os
lr=(json.load(open(sys.argv[1])).get("results") or {})
print("CURRENT:")
for k in ["ipv4Address","subnetMask","dhcpMode","startIpv4Address","endIpv4Address",
          "dnsServer","primaryDnsServer","secondaryDnsServer","domainName","leaseTime"]:
  print(f"  {k}: {lr.get(k)}")
print("\nPLAN: setLanIpv4Configuration with dhcpMode='1' (None)")
print("  ipv4Address:", os.environ.get("JIO_LAN_IP") or lr.get("ipv4Address"))
print("  subnetMask:", os.environ.get("JIO_LAN_MASK") or lr.get("subnetMask"))
print("  (other fields echoed from current get so firmware validation is happy)")
PY

  if [[ "${JIO_YES:-}" != "1" ]]; then
    read -r -p "Disable DHCP server? Type YES: " ans
    [[ "$ans" == "YES" ]] || die "aborted"
  fi

  local lan_params
  lan_params="$(python3 - "$OUT/getLanIpv4Configuration.json" <<'PY'
import json,sys,os
lr=(json.load(open(sys.argv[1])).get("results") or {})
# Send full current config, only flip dhcpMode. Avoid blanking required fields.
out=dict(lr)
out["ipv4Address"] = os.environ.get("JIO_LAN_IP") or lr.get("ipv4Address")
out["subnetMask"] = os.environ.get("JIO_LAN_MASK") or lr.get("subnetMask")
out["dhcpMode"] = "1"
# normalize bools/numbers to JSON-friendly strings where UI used strings
for k,v in list(out.items()):
  if isinstance(v, bool):
    out[k] = v
  elif v is None:
    del out[k]
print(json.dumps(out))
PY
)"

  log "setLanIpv4Configuration $lan_params"
  rpc_save setLanIpv4Configuration "$lan_params" "$OUT/apply-setLanIpv4Configuration.json" >/dev/null
  cat "$OUT/apply-setLanIpv4Configuration.json" >&2

  log "Re-read LAN..."
  rpc_save getLanIpv4Configuration '{}' "$OUT/getLanIpv4Configuration-after.json" >/dev/null
  rpc_save getLanStatus '{}' "$OUT/getLanStatus-after.json" >/dev/null
  rpc_save getApplicationsStatus '{}' "$OUT/getApplicationsStatus-after.json" >/dev/null

  {
    echo "== after disable-dhcp =="
    python3 - "$OUT" <<'PY'
import json,os,sys
out=sys.argv[1]
def R(n):
  return (json.load(open(os.path.join(out,n))).get("results") or {})
lan=R("getLanIpv4Configuration-after.json")
st=R("getLanStatus-after.json")
print("dhcpMode:", lan.get("dhcpMode"))
print("ipv4Address:", lan.get("ipv4Address"))
print("lanStatus.dhcpStatus:", st.get("dhcpStatus"))
print("lanStatus.ipv4Address:", st.get("ipv4Address"))
PY
  } | tee "$OUT/DISABLE_DHCP.txt" >&2

  log "Wrote $OUT/DISABLE_DHCP.txt — paste this back"
}

apply_ap() {
  die "apply-ap disabled: bridge RPCs return HTTP 400 on this firmware. Use disable-dhcp + set-lan-ip (see README.md)"
}

# Change LAN IP; keeps dhcpMode=1. After success, device moves to new IP.
set_lan_ip() {
  local new_ip="${JIO_LAN_IP:-}"
  [[ -n "$new_ip" ]] || die "Set JIO_LAN_IP=192.168.1.2 (example)"

  login
  rpc_save getLanIpv4Configuration '{}' "$OUT/getLanIpv4Configuration.json" >/dev/null
  rpc_save getLanStatus '{}' "$OUT/getLanStatus-before.json" >/dev/null

  local cur_ip ap_mac
  cur_ip="$(python3 -c 'import json,sys; print(((json.load(open(sys.argv[1])).get("results") or {}).get("ipv4Address") or ""))' "$OUT/getLanIpv4Configuration.json")"
  ap_mac="$(python3 -c 'import json,sys; print(((json.load(open(sys.argv[1])).get("results") or {}).get("macAddress") or ""))' "$OUT/getLanStatus-before.json")"
  if ! check_lan_ip_free "$new_ip" "$cur_ip" "$ap_mac"; then
    [[ "$JIO_FORCE" == "1" ]] || die "Target JIO_LAN_IP=$new_ip is already in use on the LAN! Run ./jio-wcgi.sh find-free-ip (e.g. 192.168.1.250) or set JIO_FORCE=1."
    log "WARNING: JIO_FORCE=1 set; proceeding despite conflict on $new_ip"
  fi

  python3 - "$OUT/getLanIpv4Configuration.json" "$new_ip" <<'PY' | tee "$OUT/set-lan-ip-plan.txt" >&2
import json,sys,os
lr=(json.load(open(sys.argv[1])).get("results") or {})
new_ip=sys.argv[2]
print("CURRENT ipv4Address:", lr.get("ipv4Address"))
print("CURRENT dhcpMode:", lr.get("dhcpMode"))
print("PLAN:")
print("  ipv4Address:", new_ip)
print("  subnetMask:", os.environ.get("JIO_LAN_MASK") or lr.get("subnetMask"))
print("  dhcpMode: 1 (keep disabled)")
print("\nAfter OK, talk to the router at https://%s/" % new_ip)
PY

  if [[ "${JIO_YES:-}" != "1" ]]; then
    read -r -p "Change LAN IP to $new_ip? Type YES: " ans
    [[ "$ans" == "YES" ]] || die "aborted"
  fi

  local lan_params
  lan_params="$(
    JIO_TOKEN="$JIO_TOKEN" python3 - "$OUT/getLanIpv4Configuration.json" "$new_ip" <<'PY'
import json,sys,os
lr=(json.load(open(sys.argv[1])).get("results") or {})
out=dict(lr)
out["ipv4Address"]=sys.argv[2]
out["subnetMask"]=os.environ.get("JIO_LAN_MASK") or lr.get("subnetMask")
out["dhcpMode"]="1"
# UI adds Bearer when IP changes
tok=os.environ.get("JIO_TOKEN") or ""
if tok:
  out["authHeader"]="Bearer "+tok
for k,v in list(out.items()):
  if v is None:
    del out[k]
print(json.dumps(out))
PY
  )"

  log "setLanIpv4Configuration $lan_params"
  # may succeed then drop the TCP session as interface renumbers
  rpc_save setLanIpv4Configuration "$lan_params" "$OUT/apply-setLanIp.json" >/dev/null || true
  cat "$OUT/apply-setLanIp.json" >&2 || true

  {
    echo "requested_new_ip=$new_ip"
    echo "old_host=$JIO_HOST"
    echo "next: export JIO_HOST=$new_ip"
    echo "then: ./jio-wcgi.sh call getLanStatus"
  } | tee "$OUT/SET_LAN_IP.txt" >&2

  log "If status was OK, switch to: export JIO_HOST=$new_ip"
  log "Wrote $OUT/SET_LAN_IP.txt"
}

radio_status() {
  login
  rpc_save getSystemStatus '{}' "$OUT/getSystemStatus.json" >/dev/null || true
  rpc_save getBasic5RadioParams '{}' "$OUT/getBasic5RadioParams.json" >/dev/null
  rpc_save getBasic24RadioParams '{}' "$OUT/getBasic24RadioParams.json" >/dev/null
  rpc_save getAccessPoints '{}' "$OUT/getAccessPoints.json" >/dev/null || true

  python3 - "$OUT" <<'PY' | tee "$OUT/RADIO_STATUS.txt" >&2
import json, os, sys
out = sys.argv[1]
def R(name):
    p = os.path.join(out, name)
    if not os.path.exists(p):
        return {}
    return json.load(open(p)).get("results") or {}

sys_st = R("getSystemStatus.json")
r5 = R("getBasic5RadioParams.json")
r24 = R("getBasic24RadioParams.json")
aps = R("getAccessPoints.json")

print("== 5 GHz Radio ==")
for k in ("mode", "wirelessMode", "channel", "currentChannel", "autoChannelStatus", "channelSpacing", "maximumTransmitPower"):
    print(f"  {k}: {r5.get(k)}")
ch5 = str(r5.get("channel") or "")
if ch5 == "0" or r5.get("currentChannel") == "Auto":
    print("  WARNING: 5 GHz channel is Auto (may pick DFS Ch 100 or collide with main router). Recommend Ch 149 (or 36).")
elif ch5.isdigit() and 52 <= int(ch5) <= 144:
    print(f"  WARNING: 5 GHz channel {ch5} is DFS; recommend non-DFS Ch 36-48 or 149-165.")

print("\n== 2.4 GHz Radio ==")
for k in ("mode", "wirelessMode", "channel", "currentChannel", "autoChannelStatus", "channelSpacing", "maximumTransmitPower"):
    print(f"  {k}: {r24.get(k)}")
print(f"  systemStatus.wireless24Ghz: {sys_st.get('wireless24Ghz')}  wireless5Ghz: {sys_st.get('wireless5Ghz')}")

if isinstance(aps, list):
    print("\n== Access Points ==")
    for ap in aps:
        print(f"  {ap.get('apName')}: ssid={ap.get('ssid')!r} status={ap.get('status')} security={ap.get('security')} wps={ap.get('wpsStatus')}")
PY
}

set_wifi_channel() {
  local ch5="${JIO_WIFI_5G_CHANNEL:-149}"
  local sp5="${JIO_WIFI_5G_SPACING:-80MHz}"
  local pwr5="${JIO_WIFI_5G_POWER:-100}"
  local mode5="${JIO_WIFI_5G_MODE:-ax}"
  local ch24="${JIO_WIFI_24G_CHANNEL:-}"
  local sp24="${JIO_WIFI_24G_SPACING:-20MHz}"
  local pwr24="${JIO_WIFI_24G_POWER:-100}"
  local mode24="${JIO_WIFI_24G_MODE:-ax}"

  python3 - "$ch5" "$sp5" "$pwr5" "$ch24" "$sp24" "$pwr24" <<'PY'
import sys
ch5, sp5, pwr5, ch24, sp24, pwr24 = sys.argv[1:7]
valid_ch5 = {"0", "36", "40", "44", "48", "149", "153", "157", "161", "165"}
valid_sp5 = {"20MHz", "40MHz", "80MHz"}
valid_pwr = {"100", "75", "50", "25", "15"}
if ch5 not in valid_ch5:
    sys.exit(f"Invalid JIO_WIFI_5G_CHANNEL={ch5!r}; allowed: {sorted(valid_ch5)}")
if sp5 not in valid_sp5:
    sys.exit(f"Invalid JIO_WIFI_5G_SPACING={sp5!r}; allowed: {sorted(valid_sp5)}")
if pwr5 not in valid_pwr:
    sys.exit(f"Invalid JIO_WIFI_5G_POWER={pwr5!r}; allowed: {sorted(valid_pwr)}")
if ch24:
    valid_ch24 = {"0"} | {str(i) for i in range(1, 12)}
    valid_sp24 = {"20MHz", "40MHz"}
    if ch24 not in valid_ch24:
        sys.exit(f"Invalid JIO_WIFI_24G_CHANNEL={ch24!r}; allowed: 0..11")
    if sp24 not in valid_sp24:
        sys.exit(f"Invalid JIO_WIFI_24G_SPACING={sp24!r}; allowed: {sorted(valid_sp24)}")
    if pwr24 not in valid_pwr:
        sys.exit(f"Invalid JIO_WIFI_24G_POWER={pwr24!r}; allowed: {sorted(valid_pwr)}")
PY

  login
  rpc_save getBasic5RadioParams '{}' "$OUT/getBasic5RadioParams-before.json" >/dev/null
  if [[ -n "$ch24" ]]; then
    rpc_save getBasic24RadioParams '{}' "$OUT/getBasic24RadioParams-before.json" >/dev/null
  fi

  {
    echo "PLAN 5 GHz: channel=$ch5 channelSpacing=$sp5 maximumTransmitPower=$pwr5 wirelessMode=$mode5"
    [[ -n "$ch24" ]] && echo "PLAN 2.4 GHz: channel=$ch24 channelSpacing=$sp24 maximumTransmitPower=$pwr24 wirelessMode=$mode24"
    echo "NOTE: Wi-Fi clients on this AP may briefly disconnect for ~10s while radio applies settings."
  } >&2

  if [[ "${JIO_YES:-}" != "1" ]]; then
    read -r -p "Apply Wi-Fi radio changes? Type YES: " ans
    [[ "$ans" == "YES" ]] || die "aborted"
  fi

  local p5
  p5="$(python3 -c 'import json,sys; print(json.dumps({"wirelessMode":sys.argv[1],"channelSpacing":sys.argv[2],"channel":sys.argv[3],"maximumTransmitPower":sys.argv[4]}))' "$mode5" "$sp5" "$ch5" "$pwr5")"
  log "setBasic5RadioParams $p5"
  rpc_save setBasic5RadioParams "$p5" "$OUT/apply-setBasic5RadioParams.json" >/dev/null
  cat "$OUT/apply-setBasic5RadioParams.json" >&2

  if [[ -n "$ch24" ]]; then
    local p24
    p24="$(python3 -c 'import json,sys; print(json.dumps({"wirelessMode":sys.argv[1],"channelSpacing":sys.argv[2],"channel":sys.argv[3],"maximumTransmitPower":sys.argv[4]}))' "$mode24" "$sp24" "$ch24" "$pwr24")"
    log "setBasic24RadioParams $p24"
    rpc_save setBasic24RadioParams "$p24" "$OUT/apply-setBasic24RadioParams.json" >/dev/null
    cat "$OUT/apply-setBasic24RadioParams.json" >&2
  fi

  log "Waiting 12s for radio to settle..."
  sleep 12
  rpc_save getBasic5RadioParams '{}' "$OUT/getBasic5RadioParams-after.json" >/dev/null || true
  cat "$OUT/getBasic5RadioParams-after.json" >&2
}

disable_mld() {
  login
  rpc_save getMldProxyConfiguration '{}' "$OUT/getMldProxyConfiguration-before.json" >/dev/null || true
  log "setMldProxyConfiguration {\"mldStatus\":false}"
  rpc_save setMldProxyConfiguration '{"mldStatus":false}' "$OUT/apply-setMldProxyConfiguration.json" >/dev/null
  cat "$OUT/apply-setMldProxyConfiguration.json" >&2
  rpc_save getMldProxyConfiguration '{}' "$OUT/getMldProxyConfiguration-after.json" >/dev/null || true
  cat "$OUT/getMldProxyConfiguration-after.json" >&2
}

verify() {
  local report="$OUT/VERIFY.txt"
  : > "$report"
  ensure_url

  python3 - "$JIO_HOST" "$URL" <<'PY' | tee -a "$report" >&2
import json, platform, re, socket, subprocess, sys

host, url = sys.argv[1], sys.argv[2]
print("== Host / Network Checks ==")
if platform.system() == "Darwin":
    r4 = subprocess.run(["route", "-n", "get", "default"], capture_output=True, text=True)
    gw4 = ""
    for line in r4.stdout.splitlines():
        if "gateway:" in line:
            gw4 = line.split("gateway:", 1)[1].strip()
    print(f"IPv4 default gateway: {gw4 or 'unknown'}")
    if gw4 and gw4 == host:
        print("  WARNING: Default gateway points to Jio AP instead of main router!")

    r6 = subprocess.run(["route", "-n", "get", "-inet6", "default"], capture_output=True, text=True)
    gw6 = ""
    for line in r6.stdout.splitlines():
        if "gateway:" in line:
            gw6 = line.split("gateway:", 1)[1].strip()
    print(f"IPv6 default gateway: {gw6 or 'none'}")

    ndp = subprocess.run(["ndp", "-rn"], capture_output=True, text=True)
    en_routers = [l.strip() for l in ndp.stdout.splitlines() if "if=en" in l]
    print(f"IPv6 RA default routers ({len(en_routers)}):")
    for l in en_routers:
        print(f"  {l}")

    ndp_p = subprocess.run(["ndp", "-pn"], capture_output=True, text=True)
    global_pfx = [l.strip() for l in ndp_p.stdout.splitlines() if re.match(r"^[23][0-9a-f]{3}:", l.strip(), re.I)]
    if global_pfx:
        print(f"Global IPv6 prefixes on LAN ({len(global_pfx)}): {', '.join(global_pfx)}")
        if len(en_routers) > 1:
            print("  WARNING: Global IPv6 prefix active alongside multiple pref=high RAs (dumb JIDU6111 AP cannot stop RAs).")
            print("           Disable IPv6 on main router (./jio-centrum.sh set-ipv4-only + reboot) so LAN clients use IPv4 cleanly.")
    else:
        print("Global IPv6 prefixes on LAN: none (clean IPv4-only LAN; any link-local AP RA is inert)")

# Probe outbound QUIC UDP:443 (1200B RFC 9000 grease version probe to Cloudflare 1.1.1.1)
pkt = bytearray(1200)
pkt[0] = 0xc0
pkt[1:5] = b"\x0a\x0a\x0a\x0a"
pkt[5] = 8
pkt[6:14] = b"\x01" * 8
pkt[14] = 8
pkt[15:23] = b"\x11" * 8
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.settimeout(1.2)
try:
    s.sendto(pkt, ("1.1.1.1", 443))
    s.recvfrom(2048)
    print("Outbound QUIC (UDP:443): OPEN (consider ./jio-centrum.sh block-quic if Jio QUIC stalls YouTube)")
except socket.timeout:
    print("Outbound QUIC (UDP:443): BLOCKED (clients cleanly fall back to TCP:443)")
except Exception as e:
    print(f"Outbound QUIC (UDP:443): probe skipped ({e})")
finally:
    s.close()
PY

  if [[ -n "$JIO_PASS" || -n "$JIO_TOKEN" ]]; then
    login
    rpc_save getLanStatus '{}' "$OUT/verify-getLanStatus.json" >/dev/null
    rpc_save getWanStatus '{}' "$OUT/verify-getWanStatus.json" >/dev/null
    rpc_save getBasic5RadioParams '{}' "$OUT/verify-getBasic5RadioParams.json" >/dev/null
    rpc_save getBasic24RadioParams '{}' "$OUT/verify-getBasic24RadioParams.json" >/dev/null || true
    rpc_save getMldProxyConfiguration '{}' "$OUT/verify-getMldProxyConfiguration.json" >/dev/null || true
    python3 - "$OUT" "$JIO_HOST" <<'PY' | tee -a "$report" >&2
import json, os, platform, re, subprocess, sys
out, host = sys.argv[1], sys.argv[2]
def R(n):
    p = os.path.join(out, n)
    if not os.path.exists(p):
        return {}
    return json.load(open(p)).get("results") or {}
lan = R("verify-getLanStatus.json")
wan = R("verify-getWanStatus.json")
r5 = R("verify-getBasic5RadioParams.json")
r24 = R("verify-getBasic24RadioParams.json")
mld = R("verify-getMldProxyConfiguration.json")
ap_mac = (lan.get("macAddress") or "").lower()

print("\n== Jio AP State ==")
print("LAN IPv4:", lan.get("ipv4Address"), "dhcpStatus:", lan.get("dhcpStatus"), "mac:", ap_mac)
print("LAN IPv6:", lan.get("ipv6Address"))
print("WAN state:", "wan4=" + str(wan.get("wan4State")), "wan6=" + str(wan.get("wan6State")))
print("5 GHz Wi-Fi:", f"ch={r5.get('channel')} ({r5.get('currentChannel')}) spacing={r5.get('channelSpacing')} power={r5.get('maximumTransmitPower')}")
if r24:
    print("2.4 GHz Wi-Fi:", f"ch={r24.get('channel')} ({r24.get('currentChannel')}) spacing={r24.get('channelSpacing')} power={r24.get('maximumTransmitPower')}")
if mld:
    print("MLD proxy:", mld.get("mldStatus"))

if lan.get("dhcpStatus") is not False:
    print("  FAIL: Jio DHCP is still enabled!")
if wan.get("wan4State") or wan.get("wan6State"):
    print("  WARNING: Jio WAN appears connected; leave WAN port empty and uplink on LAN!")
ch5 = str(r5.get("channel") or "")
if ch5 == "0" or (ch5.isdigit() and 52 <= int(ch5) <= 144):
    print("  WARNING: 5 GHz is Auto or DFS; set non-DFS channel e.g. JIO_WIFI_5G_CHANNEL=149 ./jio-wcgi.sh set-wifi-channel")
if r24 and r24.get("channelSpacing") == "40MHz":
    print("  WARNING: 2.4 GHz width is 40MHz (causes co-channel splatter); recommend JIO_WIFI_24G_CHANNEL=6 JIO_WIFI_24G_SPACING=20MHz")
if mld and mld.get("mldStatus") is True:
    print("  NOTE: MLD proxy is enabled; disable with ./jio-wcgi.sh disable-mld")

if platform.system() == "Darwin" and re.match(r"^\d+\.\d+\.\d+\.\d+$", host) and ap_mac:
    arp = subprocess.run(["arp", "-n", host], capture_output=True, text=True)
    m = re.search(r"at\s+([0-9a-f:]+)\s+on\s+", arp.stdout, re.I)
    if m:
        seen = ":".join(p.zfill(2) for p in m.group(1).lower().split(":"))
        if seen != ap_mac:
            print(f"  FAIL: ARP collision on {host}! ARP MAC={seen} != Jio AP MAC={ap_mac}")
        else:
            print(f"  ARP OK: {host} -> {seen}")
PY
  else
    log "Set JIO_PASS (or JIO_TOKEN) to also verify AP RPC state (DHCP off, radio channel, ARP MAC match)."
  fi
  log "Wrote $report"
}

call_named() {
  local method="$1"
  local params
  params="$(json_params "${2-}")"
  login
  log "call $method"
  rpc_save "$method" "$params" "$OUT/call-${method}.json" | python3 -m json.tool >&2
}

usage() {
  cat <<EOF
Jio AirFiber / JioWRT WCGI helper — AP setup without bridge RPC.

Happy path:
  export JIO_HOST=192.168.1.1 JIO_USER=admin JIO_PASS='...' JIO_SCHEME=https
  ./jio-wcgi.sh doctor
  ./jio-wcgi.sh find-free-ip            # e.g. 192.168.1.250 (avoids .2 NVR/DHCP clashes)
  ./jio-wcgi.sh disable-dhcp             # dhcpMode=1
  JIO_LAN_IP=192.168.1.250 ./jio-wcgi.sh set-lan-ip
  export JIO_HOST=192.168.1.250
  JIO_WIFI_5G_CHANNEL=149 ./jio-wcgi.sh set-wifi-channel
  ./jio-wcgi.sh verify

Commands:
  doctor             connectivity + preLogin
  find-free-ip       scan .250-.230 for an unused static IP on the LAN
  dump               inventory → out/<timestamp>/SUMMARY.txt
  disable-dhcp       set dhcpMode=1 (keeps current LAN IP unless JIO_LAN_IP set)
  set-lan-ip         requires JIO_LAN_IP=...; checks for IP conflicts; keeps dhcpMode=1
  radio-status       show 5 GHz / 2.4 GHz channels, spacing, power, SSIDs
  set-wifi-channel   set 5 GHz (default Ch 149 / 80MHz) and optional 2.4 GHz channel
  disable-mld        disable IPv6 MLD / IGMP proxy on the dumb AP
  verify             verify gateway, no IP conflict, DHCP off, radios, IPv6 RAs, QUIC
  call METHOD [JSON_PARAMS]
  probe              optional feature probes
  probe-bridge       shows bridge/UPnP RPCs return HTTP 400 on this firmware

Env:
  JIO_HOST JIO_USER JIO_PASS JIO_SCHEME JIO_URL JIO_TOKEN
  JIO_LAN_IP JIO_LAN_MASK JIO_SUBNET JIO_FORCE=1 JIO_YES=1 JIO_OUT JIO_INSECURE
  JIO_WIFI_5G_CHANNEL JIO_WIFI_5G_SPACING JIO_WIFI_5G_POWER JIO_WIFI_5G_MODE
  JIO_WIFI_24G_CHANNEL JIO_WIFI_24G_SPACING JIO_WIFI_24G_POWER JIO_WIFI_24G_MODE

See README.md for the full night runbook.
EOF
}

need curl
need python3

cmd="${1:-}"
case "$cmd" in
  doctor) doctor ;;
  find-free-ip) find_free_ip ;;
  dump) dump ;;
  probe) probe ;;
  probe-bridge) probe_bridge ;;
  disable-dhcp) disable_dhcp ;;
  set-lan-ip) set_lan_ip ;;
  radio-status) radio_status ;;
  set-wifi-channel) set_wifi_channel ;;
  disable-mld) disable_mld ;;
  verify) verify ;;
  apply-ap) apply_ap ;;
  call)
    shift
    [[ $# -ge 1 ]] || die "call <method> [params-json]"
    call_named "$@"
    ;;
  ""|-h|--help|help) usage ;;
  *) die "unknown command: $cmd" ;;
esac
