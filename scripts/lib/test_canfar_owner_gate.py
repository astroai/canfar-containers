"""canfar_owner_gate against a stub whoami (Docker-free).

python3 scripts/lib/test_canfar_owner_gate.py
"""

from __future__ import annotations

import io
import socket
import sys
import threading
from email.message import Message
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import canfar_owner_gate as g  # noqa: E402

CALLS: list[str] = []
USERS = {"good": "alice", "other": "mallory", "slow;=x": "alice"}


class Whoami(BaseHTTPRequestHandler):
    def do_GET(self) -> None:  # noqa: N802
        cookie = self.headers.get("Cookie", "")
        value = cookie.partition("CADC_SSO=")[2]
        CALLS.append(value)
        if value == "boom":
            self.send_response(500)
        elif value in USERS:
            self.send_response(302)
            self.send_header("Location", f"https://x.example/ac/users/{USERS[value]}?idType=http")
        else:
            self.send_response(401)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *a) -> None:
        pass


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


PORT = _free_port()
URL = f"http://127.0.0.1:{PORT}/ac/whoami"
REMOTE = "10.224.0.252"


def gate(**kw) -> g.OwnerGate:
    return g.OwnerGate(owner=kw.pop("owner", "alice"), whoami_url=kw.pop("url", URL), env={}, **kw)


def test_owner_from_skaha_env() -> None:
    assert g.session_owner({"skaha_username": "alice", "HOME": "/arc/home/bob"}) == "alice"
    assert g.session_owner({"HOME": "/arc/home/bob"}) == "bob"
    assert g.session_owner({"HOME": "/home/bob"}) is None
    assert g.session_owner({"skaha_username": "a b"}) is None
    assert g.session_owner({}) is None


def test_loopback_bypasses_and_remote_needs_the_owner() -> None:
    gt = gate()
    assert gt.check("127.0.0.1", None) == 200
    assert gt.check("::ffff:127.0.0.1", None) == 200
    assert gt.check(REMOTE, None) == 401
    assert gt.check(REMOTE, "a=1") == 401
    assert gt.check(REMOTE, "a=1; CADC_SSO=good") == 200
    assert gt.check(REMOTE, "CADC_SSO=other") == 401  # another user's login
    assert gt.check(REMOTE, "CADC_SSO=nope") == 401  # whoami 401


def test_verdicts_are_cached_by_cookie_hash() -> None:
    gt = gate()
    CALLS.clear()
    for _ in range(3):
        assert gt.check(REMOTE, "CADC_SSO=good") == 200
        assert gt.check(REMOTE, "CADC_SSO=other") == 401
    assert CALLS == ["good", "other"], CALLS
    assert not any("good" in k for k in gt._cache)


def test_whoami_down_or_failing_is_503_and_not_cached() -> None:
    down = gate(url=f"http://127.0.0.1:{_free_port()}/ac/whoami")
    assert down.check(REMOTE, "CADC_SSO=good") == 503
    assert not down._cache
    gt = gate()
    assert gt.check(REMOTE, "CADC_SSO=boom") == 503
    assert not gt._cache


def test_unknown_owner_or_gate_off() -> None:
    assert gate(owner=None).check(REMOTE, "CADC_SSO=good") == 503
    assert gate(owner=None).check("127.0.0.1", None) == 200
    off = g.OwnerGate(owner="alice", whoami_url=URL, env={"CANFAR_OWNER_GATE": "off"})
    assert off.check(REMOTE, None) == 200


def test_cookie_helpers() -> None:
    assert g.sso_cookie("x=1; CADC_SSO=abc; y=2") == "abc"
    assert g.sso_cookie("CADC_SSO=") is None
    assert g.strip_sso_cookie("x=1; CADC_SSO=abc; y=2") == "x=1; y=2"
    assert g.strip_sso_cookie("CADC_SSO=abc") is None


class FakeHandler:
    def __init__(self, path: str, cookie: str | None, ip: str = REMOTE) -> None:
        self.path, self.command = path, "GET"
        self.client_address = (ip, 1234)
        self.headers = Message()
        if cookie:
            self.headers["Cookie"] = cookie
        self.status = 0
        self.wfile = io.BytesIO()
        self.close_connection = False

    def send_response(self, code: int) -> None:
        self.status = code

    def send_header(self, *a) -> None:
        pass

    def end_headers(self) -> None:
        pass


def test_guard_pages_health_and_cookie_strip() -> None:
    gt = gate()
    h = FakeHandler("/session/contrib/x/", None)
    assert not g.guard(h, gt) and h.status == 401
    assert b"Log in to CANFAR, then reload" in h.wfile.getvalue()
    assert b"science-portal" in h.wfile.getvalue() and b"token=" not in h.wfile.getvalue()
    h = FakeHandler("/session/contrib/x/_canfar/healthz", None)
    assert not g.guard(h, gt) and h.status == 200 and h.wfile.getvalue() == b"ok\n"
    h = FakeHandler("/", "a=1; CADC_SSO=good")
    assert g.guard(h, gt) and h.headers.get("Cookie") == "a=1"
    h = FakeHandler("/", "CADC_SSO=good")
    assert g.guard(h, gt) and h.headers.get("Cookie") is None
    h = FakeHandler("/", "CADC_SSO=good")
    assert not g.guard(h, gate(url=f"http://127.0.0.1:{_free_port()}/")) and h.status == 503


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Whoami)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    tests = [(n, f) for n, f in globals().items() if n.startswith("test_") and callable(f)]
    for name, fn in tests:
        fn()
        print(f"ok {name}")
    print(f"{len(tests)} passed")
