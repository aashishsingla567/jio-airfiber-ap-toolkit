import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs

ROOT = Path(__file__).resolve().parents[1]
PASSWORD = 'test&+=%"\\dummy'
TOKEN = "test-session-token"


class Router(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        page = self.path.partition("page=")[2]
        self.reply(self.server.pages.get(page, ""))

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path == "/WCGI":
            req = json.loads(body)
            self.server.calls.append((req, self.headers.get("Authorization")))
            result = self.server.results.get(req["method"], {"status": "OK", "results": {}})
            self.reply(json.dumps({"result": result}))
        else:
            form = {k: v[0] for k, v in parse_qs(body.decode(), keep_blank_values=True).items()}
            self.server.forms.append(form)
            self.reply(self.server.submit(form))

    def reply(self, data):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(data.encode())


class Toolkit(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.router = HTTPServer(("127.0.0.1", 0), Router)
        self.router.pages = {}
        self.router.forms = []
        self.router.calls = []
        self.router.results = {"login": {"status": "OK", "results": {"token": TOKEN}}}
        self.router.submit = lambda form: ""
        self.addCleanup(self.router.server_close)
        threading.Thread(target=self.router.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(self.router.shutdown)
        (self.root / "sitecustomize.py").write_text("""import socket
def no_reply(*args):
    raise socket.timeout()
socket.socket.sendto = no_reply
""")
        for exe in ("curl", "python3"):
            path = self.root / exe
            path.write_text(f"""#!/bin/sh
printf '%s\\n' "$@" >> "$TRACE"
exec "{shutil.which(exe)}" "$@"
""")
            path.chmod(0o700)

    def cli(self, name, action, **kwargs):
        host = f"127.0.0.1:{self.router.server_port}"
        env = dict(PYTHONPATH=str(self.root), PATH=f"{self.root}:{os.environ['PATH']}", TRACE=str(self.root / "args"),
                   JIO_HOST=host, JIO_URL=f"http://{host}/WCGI", JIO_PASS=PASSWORD, JIO_OUT=str(self.root / "out"),
                   CENTRUM_HOST=host, CENTRUM_PASS=PASSWORD, CENTRUM_YES="1", JIO_YES="1")
        env.update(kwargs)
        return subprocess.run([ROOT / f"jio-{name}.sh", action], env=env, text=True,
                              capture_output=True, timeout=15)

    def check_private(self, result):
        logs = (result.stdout + result.stderr).encode()
        for path in self.root.rglob("*"):
            if path.is_file():
                logs += path.read_bytes()
        for secret in ("dummy", TOKEN):
            self.assertNotIn(secret.encode(), logs)

    def test_centrum_password(self):
        self.router.pages["ipMode.html"] = '<input name="IPv6Enable" CHECKED value="1">'
        result = self.cli("centrum", "status")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.router.forms[0]["users.password"], PASSWORD)
        self.check_private(result)

    def test_ap_session(self):
        result = self.cli("wcgi", "radio-status")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = {req["method"]: (req["params"], auth) for req, auth in self.router.calls}
        self.assertEqual(calls["login"][0], {"username": "admin", "password": PASSWORD})
        self.assertEqual(calls["postLogin"][0]["authHeader"], "Bearer " + TOKEN)
        self.assertEqual(calls["getBasic5RadioParams"][1], "Bearer " + TOKEN)
        self.check_private(result)

    def test_ap_rejection(self):
        self.router.results["login"] = {"status": "ERROR"}
        result = self.cli("wcgi", "radio-status")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len([r for r, _ in self.router.calls if r["method"] == "login"]), 1)
        self.check_private(result)

    def test_each_firewall_form_uses_its_own_token(self):
        pages = {"customServices.html": "QUIC_UDP443 UDP 443-443",
                 "firewallRules.html": "Enabled QUIC_UDP443 Block Always No Schedule ANY ANY",
                 "firewallRulesIPv6.html": "Enabled Outbound QUIC_UDP443 Block Always No Schedule ANY ANY"}
        for page in pages:
            self.router.pages[page] = f'<input name="token" value="add-{page}">'

        def submit(form):
            page = form["thispage"]
            if page not in pages:
                return ""
            if "add" in form.values():
                return f'<input name="token" value="save-{page}">'
            self.router.pages[page] = f'<tr class="gradeA"><td>{pages[page]}</td></tr>'
            return '<div class="msgSuccess"><p>Operation succeeded</p></div>'

        self.router.submit = submit
        result = self.cli("centrum", "block-quic")
        self.assertEqual(result.returncode, 0, result.stderr)
        tokens = [f.get("token") for f in self.router.forms if f["thispage"] in pages]
        self.assertEqual(tokens, [f"{step}-{page}" for page in pages for step in ("add", "save")])

    def test_disabled_rule_is_not_a_block(self):
        self.router.pages.update({
            "customServices.html": '<tr class="gradeA"><td>QUIC_UDP443 UDP 443-443</td></tr>',
            "firewallRules.html": '<tr class="gradeA"><td>Disabled QUIC_UDP443 Block Always No Schedule ANY ANY</td></tr>',
            "firewallRulesIPv6.html": '<tr class="gradeA"><td>Enabled Outbound QUIC_UDP443 Block Always No Schedule ANY ANY</td></tr>'})
        result = self.cli("centrum", "block-quic")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("Save" in form.values() for form in self.router.forms))

    def test_missing_token_stops_dhcp(self):
        self.router.pages["lanIPv4Config.html"] = (
            '<input name="StaticIp" value="192.168.1.1"><input name="NetMask" value="255.255.255.0">'
        )
        result = self.cli("centrum", "set-lan-dhcp")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any("Save" in form.values() for form in self.router.forms))

    def test_dhcp_readback(self):
        page = "lanIPv4Config.html"
        fields = {"StaticIp": "192.168.1.1", "NetMask": "255.255.255.0",
                  "dhcpStartIP": "192.168.1.30", "dhcpStopIP": "192.168.1.240",
                  "dhcpLeaseTime": "24", "PrimaryDns": "1.1.1.1", "SecondaryDns": "1.0.0.1"}
        html = ''.join(f'<input name="{k}" value="{v}">' for k, v in fields.items())
        html += '<input name="token" value="a"><select name="DNSServers"><option SELECTED value="1"></option></select>'
        self.router.pages[page] = html
        self.router.submit = lambda form: '<div class="msgSuccess"><p>Operation succeeded</p></div>'
        result = self.cli("centrum", "optimize-all")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual([f["thispage"] for f in self.router.forms if "Save" in f.values()], [page])
        self.router.pages[page] = html.replace('SELECTED value="1"', 'SELECTED value="3"')
        self.assertEqual(self.cli("centrum", "set-lan-dhcp").returncode, 0)

    def test_ap_rejects_unsuccessful_write(self):
        self.router.results["setBasic5RadioParams"] = {"status": "ERROR"}
        result = self.radio_change()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(any(req["method"] == "setBasic24RadioParams" for req, _ in self.router.calls))

    def radio_change(self):
        sleep = self.root / "sleep"
        sleep.write_text("#!/bin/sh\nexit 0\n")
        sleep.chmod(0o700)
        return self.cli("wcgi", "set-wifi-channel", JIO_WIFI_24G_CHANNEL="1")

    def test_ap_channel_readback(self):
        for band, channel, spacing in [("5", "149", "80MHz"), ("24", "1", "20MHz")]:
            self.router.results[f"getBasic{band}RadioParams"] = {
                "status": "OK", "results": {"channel": channel, "currentChannel": channel,
                "autoChannelStatus": False, "channelSpacing": spacing,
                "maximumTransmitPower": "100", "wirelessMode": "ax"}}
        radio = self.router.results["getBasic24RadioParams"]["results"]
        radio.update(autoChannelStatus=True, currentChannel="Auto - 1")
        result = self.radio_change()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Auto", result.stderr)
        radio.update(autoChannelStatus=False, currentChannel="1")
        result = self.radio_change()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(all(req["params"]["autoChannelStatus"] is False
                            for req, _ in self.router.calls if req["method"].startswith("setBasic")))

    def test_numeric_channel_does_not_hide_auto(self):
        self.router.results["getBasic5RadioParams"] = {"status": "OK", "results": {
            "channel": "149", "currentChannel": "Auto - 149", "autoChannelStatus": True}}
        result = self.cli("wcgi", "radio-status")
        self.assertIn("WARNING", result.stderr)

    def test_verify_scopes_dns_and_timeouts_to_this_host(self):
        with (self.root / "sitecustomize.py").open("a") as config:
            config.write("import platform\nplatform.system = lambda: 'Darwin'\n")
        for name, body in {
            "ping": "exit 0",
            "route": "echo 'interface: en0'",
            "ndp": "exit 0",
            "ipconfig": """case "$1" in
  getpacket) echo 'domain_name_server (ip_mult): {1.1.1.1, 1.0.0.1}' ;;
  getv6packet) echo 'DNS_SERVERS (ipv6_mult): {2405:201:5801:cc5e::c0a8:101}' ;;
esac""",
        }.items():
            exe = self.root / name
            exe.write_text(f"#!/bin/sh\n{body}\n")
            exe.chmod(0o700)
        for tool in ("centrum", "wcgi"):
            with self.subTest(tool=tool):
                result = self.cli(tool, "verify", JIO_PASS="", CENTRUM_PASS="")
                output = result.stdout + result.stderr
                self.assertEqual(result.returncode, 0, output)
                self.assertNotIn("clean IPv4-only LAN", output)
                self.assertNotIn("BLOCKED", output)
                self.assertIn("inconclusive", output)
                self.assertIn("1.0.0.1", output)
                self.assertIn("2405:201:5801:cc5e::c0a8:101", output)

    def test_busy_session_stops_before_any_changes(self):
        self.router.submit = lambda form: '<form id="tf1_forcedLoginForm"></form>'
        result = self.cli("centrum", "optimize-all")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(len(self.router.forms), 1)
        self.assertIn("session", result.stderr)

    def test_saved_settings_are_separate_from_lease_observations(self):
        self.router.pages.update({
            "ipMode.html": '<input name="IPv6Enable" CHECKED value="1">',
            "lanIPv6Config.html": (
                '<select name="DNSServers"><option SELECTED value="3"></option></select>'
                '<input name="PrimaryDns" value="2606:4700:4700::1111">'
                '<input name="SecondaryDns" value="2606:4700:4700::1001">'
            ),
            "firewallRulesIPv6.html": '<tr class="gradeA"><td>Enabled Outbound QUIC_UDP443 Block Always No Schedule ANY ANY</td></tr>',
        })
        result = self.cli("centrum", "status")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Saved IPv6 DNS", result.stdout)
        self.assertIn("2606:4700:4700::1111", result.stdout)
        self.assertIn("Enabled Outbound QUIC_UDP443", result.stdout)

    def test_ipv6_dhcp_readback_and_missing_token(self):
        page = "lanIPv6Config.html"
        fields = {
            "StaticIp": "2405:201:5801:cc5e::c0a8:0101",
            "PrefixLength": "64",
            "DomainName": "home.arpa",
            "PrimaryDns": "2606:4700:4700::1111",
            "SecondaryDns": "2606:4700:4700::1001",
        }
        base_html = "".join(f'<input name="{k}" value="{v}">' for k, v in fields.items())
        self.router.pages[page] = base_html + '<select name="DNSServers"><option SELECTED value="1"></option></select>'
        res_no_tok = self.cli("centrum", "set-lan-ipv6")
        self.assertNotEqual(res_no_tok.returncode, 0)
        self.assertFalse(any("Save" in f.values() for f in self.router.forms))

        self.router.pages[page] = base_html + '<input name="token" value="v6"><select name="DNSServers"><option SELECTED value="1"></option></select>'
        self.router.submit = lambda form: '<div class="msgSuccess"><p>Operation succeeded</p></div>'
        res_stale = self.cli("centrum", "set-lan-ipv6")
        self.assertNotEqual(res_stale.returncode, 0)
        self.assertIn("DNSServers", res_stale.stderr)

        self.router.pages[page] = base_html + '<input name="token" value="v6"><select name="DNSServers"><option SELECTED value="3"></option></select>'
        res_ok = self.cli("centrum", "set-lan-ipv6")
        self.assertEqual(res_ok.returncode, 0, res_ok.stderr)
        saves = [f for f in self.router.forms if "Save" in f.values()]
        self.assertEqual(saves[-1].get("token"), "v6")
