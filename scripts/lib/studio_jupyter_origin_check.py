"""Studio Jupyter through the proxy: same-origin works (XSRF + kernel WS), cross-site is refused.

The tab runs without a token, so Jupyter's Origin and XSRF checks are what stop
another site from opening kernels with the user's platform cookie.

usage: python3 studio_jupyter_origin_check.py <base-url>
  e.g. http://127.0.0.1:15060/session/contrib/<id>
"""
import base64
import http.cookiejar
import json
import os
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = sys.argv[1].rstrip("/")
u = urllib.parse.urlsplit(BASE)
ORIGIN = f"{u.scheme}://{u.netloc}"
jar = http.cookiejar.CookieJar()
op = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))


def req(method, path, body=None, headers=None):
    r = urllib.request.Request(BASE + path, data=body, method=method, headers=headers or {})
    try:
        with op.open(r, timeout=30) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


# Opening the tab starts Jupyter; wait for the Lab page (sets the _xsrf cookie).
deadline = time.time() + 240
while True:
    code, body = req("GET", "/jupyter/lab")
    if code == 200 and b"jupyter" in body.lower() and any(c.name == "_xsrf" for c in jar):
        break
    if time.time() > deadline:
        sys.exit(f"FAIL: Jupyter Lab never came up (last {code})")
    time.sleep(3)
xsrf = next(c.value for c in jar if c.name == "_xsrf")
print("lab page up, _xsrf cookie set")

# Cross-site POST without the XSRF token: refused now.
code, _ = req("POST", "/jupyter/api/kernels", b"{}",
              {"Origin": "https://evil.example", "Content-Type": "application/json"})
print("cross-site POST /api/kernels ->", code)
assert code in (403, 404), code  # 404: jupyter_server refuses a bad Origin that way

# Same-origin POST with the token (what JupyterLab sends): accepted.
code, body = req("POST", "/jupyter/api/kernels", b"{}",
                 {"Origin": ORIGIN, "X-XSRFToken": xsrf, "Content-Type": "application/json"})
print("same-origin POST /api/kernels ->", code)
assert code == 201, (code, body[:200])
kid = json.loads(body)["id"]


def ws(origin):
    s = socket.create_connection((u.hostname, u.port), timeout=20)
    key = base64.b64encode(os.urandom(16)).decode()
    cookie = "; ".join(f"{c.name}={c.value}" for c in jar)
    path = f"{u.path}/jupyter/api/kernels/{kid}/channels"
    s.sendall((f"GET {path} HTTP/1.1\r\nHost: {u.netloc}\r\nUpgrade: websocket\r\n"
               f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
               f"Origin: {origin}\r\nCookie: {cookie}\r\n\r\n").encode())
    line = s.recv(4096).split(b"\r\n", 1)[0]
    s.close()
    return line


same = ws(ORIGIN)
evil = ws("https://evil.example")
print("kernel WS same-origin ->", same)
print("kernel WS cross-site  ->", evil)
assert b" 101 " in same, same
assert b" 101 " not in evil, evil
print("PASS: Studio Jupyter same-origin OK, cross-site refused")
