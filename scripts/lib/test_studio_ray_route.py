"""Studio's /ray/ route: the user's Ray dashboard via head.json, token added here.

A fake Ray dashboard (HTTP + raw WebSocket upgrade) on loopback stands in for
a headless head; HOME is a temp dir holding ~/.canfar/lab/ray and the token.
Docker-free; ``python3 scripts/lib/test_studio_ray_route.py``.
"""

from __future__ import annotations

import importlib.util
import json
import os
import socket
import tempfile
import threading
import time
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SESSION = "studio1"
P = f"/session/contrib/{SESSION}"
TOKEN = "ray-t0ken-xyz"
HOME = Path(tempfile.mkdtemp())
SEEN: list[dict[str, str]] = []


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class FakeDashboard(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a) -> None:
        pass

    def _reply(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        SEEN.append(
            {k.lower(): v for k, v in self.headers.items()}
            | {"method": self.command, "path": self.path, "body": body.decode()}
        )
        if self.path == "/moved":
            self.send_response(302)
            self.send_header("Location", "/#/jobs")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        out = json.dumps({"path": self.path}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Set-Cookie", f"ray-authentication-token={TOKEN}; Path=/")
        self.send_header("X-Frame-Options", "SAMEORIGIN")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = _reply  # noqa: N815


def _ws_upstream(port: int) -> None:
    """Accept one upgrade per connection, record its headers, then echo bytes."""
    srv = socket.socket()
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", port))
    srv.listen(8)

    def handle(conn: socket.socket) -> None:
        data = b""
        while b"\r\n\r\n" not in data:
            chunk = conn.recv(4096)
            if not chunk:
                return
            data += chunk
        head, _, rest = data.partition(b"\r\n\r\n")
        lines = head.decode("latin-1").split("\r\n")
        rec = {"request": lines[0]}
        for line in lines[1:]:
            k, _, v = line.partition(":")
            rec[k.strip().lower()] = v.strip()
        SEEN.append(rec)
        conn.sendall(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n\r\n")
        if rest:
            conn.sendall(b"echo:" + rest)
        while True:
            chunk = conn.recv(4096)
            if not chunk:
                break
            conn.sendall(b"echo:" + chunk)
        conn.close()

    def loop() -> None:
        while True:
            conn, _ = srv.accept()
            threading.Thread(target=handle, args=(conn,), daemon=True).start()

    threading.Thread(target=loop, daemon=True).start()


def _load_proxy():
    os.environ.update(
        {
            "skaha_sessionid": SESSION,
            "HOME": str(HOME),
            "ASTROAI_TABS_FILE": str(ROOT.parent.parent / "config" / "studio-tabs.json"),
            "ASTROAI_STUDIO_STATE": tempfile.mkdtemp(),
        }
    )
    for var in ("RAY_AUTH_TOKEN", "RAY_AUTH_TOKEN_PATH", "RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS"):
        os.environ.pop(var, None)
    spec = importlib.util.spec_from_file_location("studio_ray_proxy", ROOT / "studio-canfar-proxy.py")
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


proxy = _load_proxy()
DASH_PORT, WS_PORT, PROXY_PORT = _free_port(), _free_port(), _free_port()
RAY = HOME / ".canfar" / "lab" / "ray"
CDIR = RAY / "clusters" / "c1"


def _cluster(*, mode: str = "headless", port: int | None = None, beat_age: float = 0) -> None:
    CDIR.mkdir(parents=True, exist_ok=True)
    (RAY / "active").write_text("c1\n")
    record = {
        "session_id": "mgr42",
        "ip": "127.0.0.1",
        "port": 6379,
        "dashboard_port": port or DASH_PORT,
        "manager_port": 5000,
        "mode": mode,
        "started": int(time.time()),
    }
    (CDIR / "head.json").write_text(json.dumps(record))
    beat = CDIR / "manager-heartbeat"
    beat.touch()
    t = time.time() - beat_age
    os.utime(beat, (t, t))
    (HOME / ".ray").mkdir(exist_ok=True)
    (HOME / ".ray" / "auth_token").write_text(TOKEN + "\n")


def _req(path: str, method: str = "GET", headers: dict | None = None, body: bytes | None = None):
    conn = HTTPConnection("127.0.0.1", PROXY_PORT, timeout=10)
    conn.request(method, path, body=body, headers={"Host": "workloads.canfar.net", **(headers or {})})
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp, data


def _no_frame(resp) -> None:  # noqa: ANN001
    assert resp.getheader("Content-Security-Policy") == "frame-ancestors 'none'"
    xfo = [v for k, v in resp.getheaders() if k.lower() == "x-frame-options"]
    assert xfo == ["DENY"], xfo


def test_no_cluster_says_how_to_start_one() -> None:
    if RAY.exists():
        import shutil

        shutil.rmtree(RAY)
    resp, data = _req(f"{P}/ray/", headers={"Accept": "text/html"})
    assert resp.status == 503 and b"No Ray cluster" in data, data
    assert b"canfar lab cluster start" in data and b"Start batch compute" in data
    _no_frame(resp)
    resp, data = _req(f"{P}/ray/api/jobs/", headers={"Accept": "application/json"})
    assert resp.status == 503 and json.loads(data)["error"] == "No Ray cluster is running"
    RAY.mkdir(parents=True)
    (RAY / "active").write_text("c1\n")
    resp, data = _req(f"{P}/ray/")
    assert resp.status == 503 and b"no head.json" in data


def test_stale_manager_is_not_proxied() -> None:
    _cluster(beat_age=3600)
    SEEN.clear()
    resp, data = _req(f"{P}/ray/")
    assert resp.status == 503 and b"is not running" in data and b"60 min ago" in data, data
    assert SEEN == []


def test_contributed_manager_links_to_its_dashboard() -> None:
    _cluster(mode="contributed")
    SEEN.clear()
    resp, data = _req(f"{P}/ray/")
    assert resp.status == 409 and b"/session/contrib/mgr42/dashboard/" in data
    assert SEEN == []


def test_redirects_bare_route() -> None:
    resp, _ = _req(f"{P}/ray?x=1")
    assert resp.status == 302 and resp.getheader("Location") == f"{P}/ray/?x=1"


def test_headless_head_gets_the_token_not_the_callers_credentials() -> None:
    _cluster()
    SEEN.clear()
    resp, data = _req(
        f"{P}/ray/api/jobs/?limit=5",
        headers={
            "Cookie": "dsh-auth-1=secret; astroai-onboarded=1",
            "Authorization": "Bearer someone-else",
            "X-Ray-Authorization": "Bearer nope",
        },
    )
    assert resp.status == 200 and json.loads(data) == {"path": "/api/jobs/?limit=5"}
    seen = SEEN[-1]
    assert seen["authorization"] == f"Bearer {TOKEN}"
    assert "cookie" not in seen and "x-ray-authorization" not in seen
    assert seen["host"] == f"127.0.0.1:{DASH_PORT}"
    assert resp.getheader("Set-Cookie") is None  # Ray's raw-token cookie stays out
    _no_frame(resp)
    assert TOKEN.encode() not in data


def test_upstream_redirect_stays_under_ray() -> None:
    _cluster()
    resp, _ = _req(f"{P}/ray/moved")
    assert resp.status == 302 and resp.getheader("Location") == f"{P}/ray/#/jobs"


def test_changes_need_the_token_in_a_header() -> None:
    _cluster()
    SEEN.clear()
    body = json.dumps({"entrypoint": "id"}).encode()
    for method in ("POST", "PUT", "DELETE"):
        resp, data = _req(
            f"{P}/ray/api/jobs/",
            method=method,
            body=body,
            headers={"Content-Type": "application/json", "Cookie": "dsh-auth-1=x"},
        )
        assert resp.status == 403 and b"Read-only" in data, (method, resp.status)
        _no_frame(resp)
    assert SEEN == []
    resp, data = _req(
        f"{P}/ray/api/jobs/",
        method="POST",
        body=body,
        headers={"Content-Type": "application/json", "X-Ray-Authorization": f"Bearer {TOKEN}"},
    )
    assert resp.status == 200 and SEEN[-1]["method"] == "POST"
    assert SEEN[-1]["body"] == body.decode() and SEEN[-1]["authorization"] == f"Bearer {TOKEN}"


def test_unreachable_head_is_a_clear_502() -> None:
    _cluster(port=_free_port())
    resp, data = _req(f"{P}/ray/")
    assert resp.status == 502 and b"Ray head not reachable" in data


def test_missing_token_is_a_clear_503() -> None:
    _cluster()
    (HOME / ".ray" / "auth_token").unlink()
    resp, data = _req(f"{P}/ray/")
    assert resp.status == 503 and b"No Ray token" in data


def test_websocket_is_spliced_with_the_token() -> None:
    _cluster(port=WS_PORT)
    SEEN.clear()
    sock = socket.create_connection(("127.0.0.1", PROXY_PORT), timeout=10)
    sock.sendall(
        (
            f"GET {P}/ray/api/v0/logs/stream?x=1 HTTP/1.1\r\nHost: workloads.canfar.net\r\n"
            "Connection: Upgrade\r\nUpgrade: websocket\r\nCookie: dsh-auth-1=x\r\n"
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        ).encode()
    )
    data = b""
    while b"\r\n\r\n" not in data:
        data += sock.recv(4096)
    assert data.startswith(b"HTTP/1.1 101"), data
    sock.sendall(b"ping")
    got = b""
    deadline = time.time() + 5
    while b"echo:ping" not in got and time.time() < deadline:
        got += sock.recv(4096)
    sock.close()
    assert b"echo:ping" in got
    seen = SEEN[-1]
    assert seen["request"] == "GET /api/v0/logs/stream?x=1 HTTP/1.1"
    assert seen["authorization"] == f"Bearer {TOKEN}" and "cookie" not in seen


def test_ray_head_resolve_unit() -> None:
    import ray_head

    _cluster()
    head, why = ray_head.resolve()
    assert why == "" and head and head.dashboard_url == f"http://127.0.0.1:{DASH_PORT}"
    (CDIR / "head.json").write_text(json.dumps({"ip": "x; rm -rf /", "mode": "headless"}))
    head, why = ray_head.resolve()
    assert head is None and "pod IP" in why
    (RAY / "active").write_text("../etc\n")
    assert ray_head.active_cluster() is None
    assert ray_head.bearer_matches(f"Bearer {TOKEN}", TOKEN)
    assert not ray_head.bearer_matches("Bearer caf\xe9", TOKEN)
    assert not ray_head.bearer_matches(None, TOKEN) and not ray_head.bearer_matches("x", None)


if __name__ == "__main__":
    ThreadingHTTPServer.daemon_threads = True
    dash = ThreadingHTTPServer(("127.0.0.1", DASH_PORT), FakeDashboard)
    threading.Thread(target=dash.serve_forever, daemon=True).start()
    _ws_upstream(WS_PORT)
    srv = ThreadingHTTPServer(("127.0.0.1", PROXY_PORT), proxy.DshProxyHandler)
    srv.daemon_threads = True
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    tests = [(n, f) for n, f in globals().items() if n.startswith("test_") and callable(f)]
    for name, fn in tests:
        fn()
        print(f"ok {name}")
    print(f"{len(tests)} passed")
