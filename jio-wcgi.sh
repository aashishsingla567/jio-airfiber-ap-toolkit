#!/usr/bin/env bash
# Jio AirFiber / JioWRT JSON-RPC helper (offline-friendly)
#
# Night AP path (see README.md):
#   export JIO_HOST=192.168.1.1 JIO_USER=admin JIO_PASS='...' JIO_SCHEME=https
#   ./jio-wcgi.sh doctor
#   ./jio-wcgi.sh disable-dhcp
#   JIO_LAN_IP=192.168.1.2 ./jio-wcgi.sh set-lan-ip
#   export JIO_HOST=192.168.1.2
#   ./jio-wcgi.sh call getLanStatus
#
# Outputs: out/<timestamp>/  (gitignored — do not publish)

set -euo pipefail

JIO_HOST="${JIO_HOST:-192.168.1.1}"
JIO_USER="${JIO_USER:-admin}"
JIO_PASS="${JIO_PASS:-}"
JIO_SCHEME="${JIO_SCHEME:-}"          # auto if empty: try https then http
JIO_INSECURE="${JIO_INSECURE:-1}"
JIO_TOKEN="${JIO_TOKEN:-}"

ROOT="$(cd "$(dirname "$0")" && pwd)"
STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${JIO_OUT:-$ROOT/out/$STAMP}"
mkdir -p "$OUT"

# logs go to stderr + run.log — never stdout (stdout is for JSON)
log() { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*" | tee -a "$OUT/run.log" >&2; }
die() { log "ERROR: $*"; exit 1; }

need() { command -v "$1" >/dev/null 2>&1 || die "missing dependency: $1"; }

curl_base() {
  local args=(curl -sS --connect-timeout 5 --max-time 60)
  if [[ "$JIO_INSECURE" == "1" ]]; then
    args+=(-k)
  fi
  printf '%s\0' "${args[@]}"
}

resolve_url() {
  if [[ -n "${JIO_URL:-}" ]]; then
    printf '%s' "$JIO_URL"
    return
  fi
  if [[ -n "$JIO_SCHEME" ]]; then
    printf '%s://%s/WCGI' "$JIO_SCHEME" "$JIO_HOST"
    return
  fi
  # auto-detect
  local scheme code
  for scheme in https http; do
    code="$(curl -sS -k --connect-timeout 3 --max-time 5 -o /dev/null -w '%{http_code}' \
      -X POST "${scheme}://${JIO_HOST}/WCGI" \
      -H 'Content-Type: application/json' \
      -d '{"jsonrpc":"2.0","method":"preLogin","params":{},"id":"0"}' 2>/dev/null || true)"
    if [[ "$code" != "000" && -n "$code" ]]; then
      log "Auto-detected ${scheme}://$JIO_HOST/WCGI (HTTP $code)"
      printf '%s://%s/WCGI' "$scheme" "$JIO_HOST"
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

cmd = ["curl", "-sS", "--connect-timeout", "5", "--max-time", "60",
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

  log "login as ${JIO_USER}@${JIO_HOST}..."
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
    for scheme in https http; do
      echo "-- $scheme://$JIO_HOST/ --"
      curl -k -sS --connect-timeout 3 --max-time 5 -D - -o "$OUT/doctor-root-$scheme.body" \
        -w "http_code=%{http_code}\n" "$scheme://$JIO_HOST/" 2>&1 | head -40 || true
      echo "body_head:"
      head -c 200 "$OUT/doctor-root-$scheme.body" 2>/dev/null; echo
      echo
    done
    echo "== POST /WCGI preLogin =="
    for scheme in https http; do
      echo "-- $scheme://$JIO_HOST/WCGI --"
      curl -k -sS --connect-timeout 3 --max-time 8 \
        -o "$OUT/doctor-prelogin-$scheme.json" -w "http_code=%{http_code}\n" \
        -X POST "$scheme://$JIO_HOST/WCGI" \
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

# Safe path for this firmware: bridge RPCs are 400-dead.
# Disable DHCP only; keep current LAN IP unless JIO_LAN_IP is set.
disable_dhcp() {
  login
  rpc_save getLanIpv4Configuration '{}' "$OUT/getLanIpv4Configuration.json" >/dev/null
  rpc_save getLanStatus '{}' "$OUT/getLanStatus-before.json" >/dev/null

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
  ./jio-wcgi.sh disable-dhcp          # dhcpMode=1
  JIO_LAN_IP=192.168.1.2 ./jio-wcgi.sh set-lan-ip
  export JIO_HOST=192.168.1.2
  ./jio-wcgi.sh call getLanStatus

Commands:
  doctor         connectivity + preLogin
  dump           inventory → out/<timestamp>/SUMMARY.txt
  disable-dhcp   set dhcpMode=1 (keeps current LAN IP unless JIO_LAN_IP set)
  set-lan-ip     requires JIO_LAN_IP=...; keeps dhcpMode=1
  call METHOD [JSON_PARAMS]
  probe          optional feature probes
  probe-bridge   shows bridge/UPnP RPCs return HTTP 400 on this firmware

Env:
  JIO_HOST JIO_USER JIO_PASS JIO_SCHEME JIO_URL JIO_TOKEN
  JIO_LAN_IP JIO_LAN_MASK JIO_YES=1 JIO_OUT JIO_INSECURE

See README.md for the full night runbook.
EOF
}

need curl
need python3

cmd="${1:-}"
case "$cmd" in
  doctor) doctor ;;
  dump) dump ;;
  probe) probe ;;
  probe-bridge) probe_bridge ;;
  disable-dhcp) disable_dhcp ;;
  set-lan-ip) set_lan_ip ;;
  apply-ap) apply_ap ;;
  call)
    shift
    [[ $# -ge 1 ]] || die "call <method> [params-json]"
    call_named "$@"
    ;;
  ""|-h|--help|help) usage ;;
  *) die "unknown command: $cmd" ;;
esac
