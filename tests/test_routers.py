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
            form = dict((k, v[0]) for k, v in parse_qs(body.decode(), keep_blank_values=True).items())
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
        for exe in ("curl", "python3"):
            path = self.root / exe
            path.write_text(f"""#!/bin/sh
printf '%s\\n' "$@" >> "$TRACE"
exec "{shutil.which(exe)}" "$@"
""")
            path.chmod(0o700)

    def cli(self, name, action, **kwargs):
        host = f"127.0.0.1:{self.router.server_port}"
        env = dict(PATH=f"{self.root}:{os.environ['PATH']}", TRACE=str(self.root / "args"),
                   JIO_HOST=host, JIO_URL=f"http://{host}/WCGI", JIO_PASS=PASSWORD, JIO_OUT=str(self.root / "out"),
                   CENTRUM_HOST=host, CENTRUM_PASS=PASSWORD, CENTRUM_YES="1", JIO_YES="1")
        env.update(kwargs)
        return subprocess.run([ROOT / f"jio-{name}.sh", action], env=env, text=True,
                              capture_output=True, timeout=15)

    def check_private(self, result):
        logs = result.stdout + result.stderr
        for path in self.root.rglob("*"):
            if path.is_file():
                logs += path.read_text()
        for secret in ("dummy", TOKEN):
            self.assertNotIn(secret, logs)

    def test_centrum_password(self):
        result = self.cli("centrum", "status")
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
