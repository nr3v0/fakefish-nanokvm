#!/usr/bin/env python3
"""A stand-in for the NanoKVM HTTP API, enough to exercise the scripts.
Usage: fake-nanokvm.py <port> <workdir>
  <workdir>/data/   plays the device's /data folder (the fake ssh writes here too)
  <workdir>/calls.log, <workdir>/logins   what was called, and how many login attempts
Login really decrypts the password the way the device does (openssl, MD5 key derivation),
so the scripts' encryption is checked. Also serves /iso/<name> as a 4096-byte download."""
import base64, json, os, subprocess, sys, urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

work = sys.argv[2]
data_dir = os.path.join(work, "data")
os.makedirs(data_dir, exist_ok=True)
USER, PASSWORD, TOKEN = "admin", 'p@ss "w0rd', "tok-12345"
state = {"pwr": False, "mounted": "", "stuck": os.path.exists(os.path.join(work, "stuck")), "expire_once": False}


def log(line):
    with open(os.path.join(work, "calls.log"), "a") as f:
        f.write(line + "\n")


def decrypt(enc):
    raw = base64.b64decode(urllib.parse.unquote(enc))
    out = subprocess.run(["openssl", "enc", "-d", "-aes-256-cbc", "-md", "md5", "-pass", "pass:nanokvm-sipeed-2024"],
                         input=raw, capture_output=True)
    return out.stdout.decode(errors="replace") if out.returncode == 0 else None


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, data=None, code=0, msg="success", http=200, headers=()):
        body = json.dumps({"code": code, "msg": msg, "data": data}).encode()
        self.send_response(http)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_HEAD(self):
        self.send_response(200)
        self.send_header("Content-Length", "4096")
        self.end_headers()

    def handle_any(self):
        path = self.path.split("?")[0]
        if os.path.exists(os.path.join(work, "https-only")):   # HTTPS was turned on: HTTP redirects
            self.send_response(307)
            self.send_header("Location", "https://%s%s" % (self.headers.get("Host", ""), self.path))
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}") if n else {}
        if path.startswith("/iso/"):
            self.send_response(200)
            self.send_header("Content-Length", "4096")
            self.end_headers()
            self.wfile.write(b"x" * 4096)
            return
        if path == "/api/auth/login":
            with open(os.path.join(work, "logins"), "a") as f:
                f.write("x")
            if body.get("username") == USER and decrypt(body.get("password", "")) == PASSWORD:
                return self.reply({"token": TOKEN}, headers=[("Set-Cookie", "nano-kvm-token=%s; Path=/" % TOKEN)])
            return self.reply(None, code=-2, msg="invalid username or password")
        if "nano-kvm-token=" + TOKEN not in (self.headers.get("Cookie") or ""):
            return self.reply(None, code=-1, msg="unauthorized", http=401)
        if os.path.exists(os.path.join(work, "expire-once")):   # simulate an expired session
            os.remove(os.path.join(work, "expire-once"))
            return self.reply(None, code=-1, msg="unauthorized", http=401)
        log("%s %s %s" % (self.command, path, json.dumps(body, sort_keys=True)))
        if path == "/api/vm/gpio" and self.command == "GET":
            return self.reply({"pwr": state["pwr"], "hdd": False})
        if path == "/api/vm/gpio":
            if body["type"] == "power":
                if not state["pwr"]:
                    state["pwr"] = True
                elif not os.path.exists(os.path.join(work, "stuck")):
                    state["pwr"] = False          # short press: OS shuts down; long press: forced off
            return self.reply()
        # Virtual Disk: state["disk"] = the mass-storage function exists. With no image mounted
        # it serves the data partition, which is what GET reports as "disk".
        if path == "/api/vm/device/virtual" and self.command == "GET":
            return self.reply({"network": False, "media": False, "disk": state.get("disk", False) and not state["mounted"]})
        if path == "/api/vm/device/virtual":
            raw = state.get("disk", False) and not state["mounted"]
            want = body.get("enable", not raw)
            if os.path.exists(os.path.join(work, "old-firmware")):   # ignores "enable": plain toggle
                want = not raw
            if want and not state.get("disk", False):
                state["disk"] = True
            elif want and "enable" not in body or os.path.exists(os.path.join(work, "old-firmware")) and want:
                state["disk"], state["mounted"] = True, ""
            elif not want:
                state["disk"], state["mounted"] = False, ""
            return self.reply({"on": state["disk"]})
        files = ["/data/" + f for f in sorted(os.listdir(data_dir)) if not f.endswith(".part")]
        if path == "/api/storage/image":
            return self.reply({"files": files})
        if path == "/api/storage/image/mounted":
            return self.reply({"file": state["mounted"]})
        if path == "/api/storage/image/mount":
            if body.get("file") and body["file"] not in files:
                return self.reply(None, code=-3, msg="image not found")
            if not state.get("disk", False):
                return self.reply(None, code=-2, msg="mount image failed")
            if not body.get("file") and state["mounted"] and os.path.exists(os.path.join(work, "in-use")):
                return self.reply(None, code=-11, msg="the target machine is using the medium")
            state["mounted"] = body.get("file", "")
            return self.reply()
        if path == "/api/storage/image/delete":
            os.remove(os.path.join(data_dir, os.path.basename(body["file"])))
            return self.reply()
        if path == "/api/download/image":
            name = os.path.basename(body["file"].split("?")[0])
            with open(os.path.join(data_dir, name), "wb") as f:
                f.write(b"x" * 4096)
            return self.reply({"status": "in_progress"})
        if path == "/api/download/image/status":
            return self.reply({"status": "idle", "file": "", "percentage": ""})
        self.reply(None, code=-9, msg="not found", http=404)

    do_GET = do_POST = handle_any


HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
