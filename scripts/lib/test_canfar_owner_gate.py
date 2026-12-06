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
from urllib.parse import parse_qs, urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent))
import canfar_owner_gate as g  # noqa: E402

CALLS: list[str] = []
USERS = {"good": "alice", "other": "mallory", "slow;=x": "alice"}


TOKENS = {"tok-alice": "alice", "tok-mallory": "mallory"}
PASSWORDS = {("alice", "pw-alice"): "tok-alice", ("alice", "pw-bad-token"): "tok-mallory"}
LOGINS: list[str] = []


class Whoami(BaseHTTPRequestHandler):
    def do_POST(self) -> None:  # noqa: N802
        form = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        user, pw = form["username"][0], form["password"][0]
        LOGINS.append(user)
        token = PASSWORDS.get((user, pw))
        body = token.encode() if token else b""
        self.send_response(500 if pw == "boom" else 200 if token else 401)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self) -> None:  # noqa: N802
        auth = self.headers.get("Authorization", "")
        if auth.startswith("Bearer "):
            user = TOKENS.get(auth[7:])
            self.send_response(302 if user else 401)
            if user:
                self.send_header("Location", f"https://x.example/ac/users/{user}?idType=http")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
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
LOGIN_URL = f"http://127.0.0.1:{PORT}/ac/login"
REMOTE = "10.224.0.252"
PFX = "/session/contrib/abc123"


def gate(**kw) -> g.OwnerGate:
    return g.OwnerGate(
        owner=kw.pop("owner", "alice"),
        whoami_url=kw.pop("url", URL),
        login_url=kw.pop("login_url", LOGIN_URL),
        prefix=kw.pop("prefix", PFX),
        env={},
        **kw,
    )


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
    def __init__(
        self,
        path: str,
        cookie: str | None,
        ip: str = REMOTE,
        *,
        method: str = "GET",
        body: bytes = b"",
        headers: dict[str, str] | None = None,
    ) -> None:
        self.path, self.command = path, method
        self.client_address = (ip, 1234)
        self.headers = Message()
        if cookie:
            self.headers["Cookie"] = cookie
        for k, v in (headers or {}).items():
            self.headers[k] = v
        if body:
            self.headers["Content-Length"] = str(len(body))
        self.rfile = io.BytesIO(body)
        self.status = 0
        self.sent: dict[str, str] = {}
        self.wfile = io.BytesIO()
        self.close_connection = False

    def send_response(self, code: int) -> None:
        self.status = code

    def send_header(self, name: str, value: str) -> None:
        self.sent[name] = value

    def end_headers(self) -> None:
        pass


def test_guard_pages_health_and_cookie_strip() -> None:
    gt = gate()
    h = FakeHandler("/session/contrib/x/", None)
    assert not g.guard(h, gt) and h.status == 401
    page = h.wfile.getvalue()
    assert b"Log in to CANFAR" in page and b'name="password"' in page
    assert f'action="{PFX}/_canfar/login"'.encode() in page and b'value="alice"' in page
    assert b"token=" not in page
    h = FakeHandler("/session/contrib/x/_canfar/healthz", None)
    assert not g.guard(h, gt) and h.status == 200 and h.wfile.getvalue() == b"ok\n"
    h = FakeHandler("/", "a=1; CADC_SSO=good")
    assert g.guard(h, gt) and h.headers.get("Cookie") == "a=1"
    h = FakeHandler("/", "CADC_SSO=good")
    assert g.guard(h, gt) and h.headers.get("Cookie") is None
    h = FakeHandler("/", "CADC_SSO=good")
    assert not g.guard(h, gate(url=f"http://127.0.0.1:{_free_port()}/")) and h.status == 503



def _post_login(gt: g.OwnerGate, fields: dict[str, str], **headers: str) -> FakeHandler:
    h = FakeHandler(
        f"{PFX}/_canfar/login",
        None,
        method="POST",
        body=urlencode(fields).encode(),
        headers={"Content-Type": "application/x-www-form-urlencoded", **headers},
    )
    assert not g.guard(h, gt)
    return h


def test_login_form_sets_a_session_cookie() -> None:
    gt = gate()
    h = _post_login(gt, {"username": "alice", "password": "pw-alice", "next": f"{PFX}/lab/"},
                    **{"X-Forwarded-Proto": "https", "Origin": "https://w.example", "Host": "w.example"})
    assert h.status == 303, h.status
    assert h.sent["Location"] == f"{PFX}/lab/"
    cookie = h.sent["Set-Cookie"]
    assert cookie.startswith("canfar_gate=") and f"Path={PFX};" in cookie
    assert "HttpOnly" in cookie and "Secure" in cookie and "SameSite=Lax" in cookie
    value = cookie.split(";")[0].partition("=")[2]
    assert "tok-alice" not in cookie and len(value) > 30
    assert gt.check(REMOTE, f"x=1; canfar_gate={value}") == 200
    assert gt.check(REMOTE, "canfar_gate=forged") == 401
    # Tools never see it.
    h = FakeHandler(f"{PFX}/", f"a=1; canfar_gate={value}")
    assert g.guard(h, gt) and h.headers.get("Cookie") == "a=1"
    # Logout forgets it.
    h = FakeHandler(f"{PFX}/_canfar/logout", f"canfar_gate={value}")
    assert not g.guard(h, gt) and h.status == 303 and "Max-Age=0" in h.sent["Set-Cookie"]
    assert gt.check(REMOTE, f"canfar_gate={value}") == 401


def test_login_refusals() -> None:
    gt = gate()
    LOGINS.clear()
    h = _post_login(gt, {"username": "mallory", "password": "pw-mallory"})
    assert h.status == 403 and b"another CANFAR user" in h.wfile.getvalue()
    assert LOGINS == [], "another user's name never reaches CADC"
    h = _post_login(gt, {"username": "alice", "password": "wrong"})
    assert h.status == 401 and b"Wrong username or password" in h.wfile.getvalue()
    assert "Set-Cookie" not in h.sent and b"wrong" not in h.wfile.getvalue()
    # CADC says OK, but the token belongs to someone else.
    h = _post_login(gt, {"username": "alice", "password": "pw-bad-token"})
    assert h.status == 401 and "Set-Cookie" not in h.sent
    h = _post_login(gt, {"username": "alice", "password": "boom"})
    assert h.status == 503
    h = _post_login(gt, {"username": "alice", "password": "pw-alice"},
                    Origin="https://evil.example", Host="w.example")
    assert h.status == 403 and "Set-Cookie" not in h.sent
    down = gate(login_url=f"http://127.0.0.1:{_free_port()}/ac/login")
    assert _post_login(down, {"username": "alice", "password": "pw-alice"}).status == 503


def test_login_rate_limit() -> None:
    gt = gate()
    for _ in range(g.MAX_FAILURES):
        assert _post_login(gt, {"username": "alice", "password": "wrong"}).status == 401
    LOGINS.clear()
    assert _post_login(gt, {"username": "alice", "password": "pw-alice"}).status == 429
    assert LOGINS == []


def test_safe_next_stays_in_the_session() -> None:
    gt = gate()
    assert gt.safe_next(f"{PFX}/lab/tree?x=1") == f"{PFX}/lab/tree?x=1"
    for bad in (None, "", "https://evil.example/", "//evil.example/", "/other/", f"{PFX}x/",
                f"{PFX}/_canfar/login", "/\\evil.example", f"{PFX}/\nx"):
        assert gt.safe_next(bad) == f"{PFX}/", bad
    page = gt.login_page("", '"><script>alert(1)</script>')
    assert b"<script>alert" not in page


def test_several_sso_cookies_any_valid_one_wins() -> None:
    gt = gate()
    assert gt.check(REMOTE, "CADC_SSO=good; CADC_SSO=nope") == 200
    assert gt.check(REMOTE, "CADC_SSO=nope; CADC_SSO=good") == 200


if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", PORT), Whoami)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    tests = [(n, f) for n, f in globals().items() if n.startswith("test_") and callable(f)]
    for name, fn in tests:
        fn()
        print(f"ok {name}")
    print(f"{len(tests)} passed")
