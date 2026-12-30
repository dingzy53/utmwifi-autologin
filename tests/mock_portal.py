#!/usr/bin/env python3
"""Mock UTMWiFi captive portal for the tests (standard library only).

It copies the behaviour of the real network that matters to the scripts:

  GET  /hotspot-detect.html         "Success" when logged in; otherwise a 302 to
                                    /portal?<session params>, like the campus network
  GET  /portal?...                  login page; hidden fields filled in from the query
  POST /SubscriberPortal/hotspotlogin
                                    records the form; the right password logs you in
  GET  /_logout                     back to the captive state (test helper)
  GET  /_posts                      JSON list of all recorded login POSTs (test helper)

Usage: MOCK_PASSWORD=... mock_portal.py PORT [--action URL] [--logged-in]
  MOCK_PASSWORD the password that logs you in (an env var, so any characters survive)
  --action     form action to put in the page (default: this server's login URL);
               used to test that the scripts refuse to send the password elsewhere
  --logged-in  start in the logged-in state
"""
import html
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlencode, urlsplit

SESSION = {
    "sip": "sz.example.test",
    "mac": "00:11:22:33:44:55",
    "uip": "192.0.2.10",
    "client_mac": "66:77:88:99:AA:BB",
    "dn": "sz.example.test",
    "url": "http://captive.apple.com/hotspot-detect.html?a=1&b=2&q=O'Brien&quot;",
    "ssid": "UTMWiFi",
}

PAGE = """<!DOCTYPE html>
<html><head><title>Identity Authentication System</title></head>
<body>
<form class="m-login__form m-form" name="login" method=POST action="{action}">
<input class="form-control m-input" type="text" name="username" autocomplete="username">
<input class="form-control m-input" type="password" name="password">
{hidden}
<button type="submit">Log in</button>
</form>
</body></html>
"""

state = {"logged_in": False, "posts": []}
lock = threading.Lock()


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, body=b"", ctype="text/html", headers=None):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        u = urlsplit(self.path)
        base = f"http://127.0.0.1:{self.server.server_port}"
        if u.path == "/hotspot-detect.html":
            if state["logged_in"]:
                self._send(200, b"<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>")
            else:
                self._send(302, headers={"Location": f"{base}/portal?{urlencode(SESSION)}"})
        elif u.path == "/portal":
            q = {k: v[0] for k, v in parse_qs(u.query).items()}
            hidden = "\n".join(
                f'<input type="hidden" name="{n}" value="{html.escape(q.get(n, ""), quote=True)}">'
                for n in SESSION
            )
            action = self.server.action or f"{base}/SubscriberPortal/hotspotlogin"
            self._send(200, PAGE.format(action=action, hidden=hidden).encode())
        elif u.path == "/logout.php":
            self._send(200, b"<html><body>Login successful</body></html>")
        elif u.path == "/_logout":
            state["logged_in"] = False
            self._send(200, b"ok", "text/plain")
        elif u.path == "/_posts":
            with lock:
                self._send(200, json.dumps(state["posts"]).encode(), "application/json")
        else:
            self._send(404, b"not found", "text/plain")

    def do_POST(self):
        u = urlsplit(self.path)
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length).decode("utf-8")
        form = {k: v[0] for k, v in parse_qs(raw, keep_blank_values=True).items()}
        with lock:
            state["posts"].append(form)
        if u.path != "/SubscriberPortal/hotspotlogin":
            self._send(404, b"not found", "text/plain")
        elif form.get("password") == self.server.password:
            state["logged_in"] = True
            self._send(self.server.redirect, headers={"Location": "/logout.php?res=success"})
        else:
            self._send(200, b"<html><body>Login failed: wrong UTMID or password. " + raw.encode() + b"</body></html>")

    def log_message(self, *args):
        pass


def main():
    args = sys.argv[1:]
    if not args or "MOCK_PASSWORD" not in os.environ:
        sys.exit(__doc__)
    port, password = int(args[0]), os.environ["MOCK_PASSWORD"]
    if "--multiline" in args:
        SESSION["ssid"] = "line1\r\nline2"
    srv = ThreadingHTTPServer(("127.0.0.1", port), Handler)
    srv.password = password
    srv.redirect = 307 if "--redirect-307" in args else 302
    srv.action = args[args.index("--action") + 1] if "--action" in args else None
    state["logged_in"] = "--logged-in" in args
    srv.serve_forever()


if __name__ == "__main__":
    main()
