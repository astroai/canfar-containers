"""Owner gate for a contributed session's :5000 front (docs/SECURITY.md).

Skaha's ingress forwards anyone who knows the session URL, unauthenticated,
and other pods can reach the pod IP. So every request that does not come from
loopback must prove it is the session owner, in one of two ways:

* the gate's own login cookie (``canfar_gate``), set after the owner logs in
  on the gate's login form. The gate sends the username and password to CADC's
  login service, checks the token it returns with whoami, and keeps only a
  random session key. The cookie is ``HttpOnly`` and scoped to
  ``/session/contrib/<id>``. The CANFAR Science Portal does not leave a
  ``.canfar.net`` cookie in the browser, so this is the usual way in;
* a ``CADC_SSO`` cookie (the CANFAR login cookie, when a browser has one),
  checked with CADC's whoami: an authenticated call answers 302 to
  ``/ac/users/<username>``.

Anything else is refused (fail closed).

* Owner: ``skaha_username`` (set by Skaha's launch template), else the
  ``/arc/home/<user>`` HOME it also sets. Unknown owner: every remote request
  gets 503.
* The login form only accepts the owner's username: other names never reach
  CADC, so the form can't be used to test other people's passwords. Failed
  logins are rate limited.
* ``CANFAR_WHOAMI_URL`` and ``CANFAR_LOGIN_URL`` override the CADC endpoints
  (tests use stubs).
* ``CANFAR_OWNER_GATE=off`` turns the gate off (local functional tests only;
  Skaha does not let users set env on contributed sessions).
* ``CADC_SSO`` verdicts are cached by the SHA-256 of the cookie value: allowed
  5 min, refused 30 s; whoami errors are not cached. Cookie values,
  passwords and tokens are never logged.
* ``/_canfar/healthz`` answers ``ok`` without a cookie and reveals nothing
  (Skaha's probes are TCP; this is for people and tools).

Stdlib only. Used by studio-, openscience- and orx-canfar-proxy.py; the
terminal image's ghostty-web server has the same rules in
canfar-owner-gate.mjs.
"""

from __future__ import annotations

import hashlib
import html
import ipaddress
import os
import re
import secrets
import sys
import threading
import time
import urllib.error
import urllib.request
from collections import deque
from typing import Any
from urllib.parse import parse_qs, urlencode, urlsplit

COOKIE_NAME = "CADC_SSO"
GATE_COOKIE = "canfar_gate"
DEFAULT_WHOAMI_URL = "https://cadc-west-01.canfar.net/ac/whoami"
DEFAULT_LOGIN_URL = "https://cadc-west-01.canfar.net/ac/login"
HEALTH_SUFFIX = "/_canfar/healthz"
LOGIN_SUFFIX = "/_canfar/login"
LOGOUT_SUFFIX = "/_canfar/logout"
PORTAL_URL = "https://www.canfar.net/science-portal"
ALLOW_TTL_S = 300.0
DENY_TTL_S = 30.0
SESSION_TTL_S = 7 * 86400
WHOAMI_TIMEOUT_S = 10.0
LOGIN_TIMEOUT_S = 20.0
MAX_FAILURES = 5
FAILURE_WINDOW_S = 300.0
MAX_FORM_BYTES = 8192
_USER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._@-]{0,63}$")
_SID_RE = re.compile(r"^[A-Za-z0-9]{1,64}$")

_STYLE = (
    "body{font-family:system-ui,sans-serif;max-width:26rem;margin:12vh auto;padding:0 1rem;"
    "color:#222}h1{font-size:1.4rem}label{display:block;margin:.8rem 0 .2rem}"
    "input{box-sizing:border-box;width:100%;padding:.5rem;font-size:1rem}"
    "button{margin-top:1rem;padding:.5rem 1.2rem;font-size:1rem}"
    ".err{color:#a00}.note{color:#555;font-size:.9rem}a{color:#0b5cad}"
)

UNAVAILABLE_HTML = b"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Login check unavailable</title></head>
<body style="font-family:system-ui,sans-serif;max-width:36rem;margin:15vh auto;padding:0 1rem">
<h1>Cannot check your CANFAR login right now</h1>
<p>Reload in a minute. If it persists, CANFAR's login service may be down.</p>
</body></html>
"""

OWNER_UNKNOWN_HTML = b"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Session owner unknown</title></head>
<body style="font-family:system-ui,sans-serif;max-width:36rem;margin:15vh auto;padding:0 1rem">
<h1>This session does not know its owner</h1>
<p>It refuses every connection. Start a new session from the CANFAR Science Portal.</p>
</body></html>
"""


def session_owner(env: dict[str, str] | None = None) -> str | None:
    """The CANFAR user this session belongs to, or None."""
    env = os.environ if env is None else env
    name = (env.get("skaha_username") or "").strip()
    if not name:
        home = (env.get("HOME") or "").rstrip("/")
        match = re.fullmatch(r"/arc/home/([^/]+)", home)
        name = match.group(1) if match else ""
    return name if _USER_RE.match(name) else None


def session_prefix(env: dict[str, str] | None = None) -> str:
    """``/session/contrib/<id>`` for a Skaha session, else ``""``."""
    env = os.environ if env is None else env
    sid = (env.get("skaha_sessionid") or "").strip()
    return f"/session/contrib/{sid}" if _SID_RE.match(sid) else ""


def is_loopback(addr: str) -> bool:
    try:
        ip = ipaddress.ip_address(addr)
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return ip.is_loopback


def cookie_values(cookie_header: str | None, name: str) -> list[str]:
    """Every non-empty value of cookie ``name`` (browsers may send several)."""
    if not cookie_header:
        return []
    out = []
    for part in cookie_header.split(";"):
        key, sep, val = part.strip().partition("=")
        if sep and key.strip() == name and val.strip():
            out.append(val.strip())
    return out


def sso_cookie(cookie_header: str | None) -> str | None:
    """The last CADC_SSO value from a Cookie header, or None."""
    values = cookie_values(cookie_header, COOKIE_NAME)
    return values[-1] if values else None


def strip_sso_cookie(cookie_header: str | None) -> str | None:
    """The Cookie header without the gate's cookies (tools never see them)."""
    if not cookie_header:
        return cookie_header
    drop = {COOKIE_NAME, GATE_COOKIE}
    kept = [
        p.strip()
        for p in cookie_header.split(";")
        if p.strip() and p.strip().partition("=")[0].strip() not in drop
    ]
    return "; ".join(kept) or None


def _hash(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8", "surrogateescape")).hexdigest()


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args: Any, **kwargs: Any) -> None:
        return None


class OwnerGate:
    """Decides whether a request may reach the session's tools."""

    def __init__(
        self,
        owner: str | None = None,
        whoami_url: str | None = None,
        *,
        login_url: str | None = None,
        prefix: str | None = None,
        enabled: bool | None = None,
        env: dict[str, str] | None = None,
    ) -> None:
        env = os.environ if env is None else env
        self.owner = owner if owner is not None else session_owner(env)
        self.whoami_url = whoami_url or env.get("CANFAR_WHOAMI_URL") or DEFAULT_WHOAMI_URL
        self.login_url = login_url or env.get("CANFAR_LOGIN_URL") or DEFAULT_LOGIN_URL
        self.prefix = prefix if prefix is not None else session_prefix(env)
        if enabled is None:
            enabled = (env.get("CANFAR_OWNER_GATE") or "").strip().lower() not in {
                "off", "0", "false", "no"
            }
        self.enabled = enabled
        self._cache: dict[str, tuple[float, bool]] = {}
        self._sessions: dict[str, float] = {}
        self._failures: deque[float] = deque()
        self._locks: dict[str, threading.Lock] = {}
        self._lock = threading.Lock()
        self._opener = urllib.request.build_opener(_NoRedirect)

    def describe(self) -> str:
        if not self.enabled:
            return "owner gate OFF (CANFAR_OWNER_GATE=off): every caller reaches the tools"
        if not self.owner:
            return (
                "owner gate: session owner unknown (no skaha_username, HOME not "
                "/arc/home/<user>); refusing every remote request"
            )
        return f"owner gate: only {self.owner} (login form or CADC_SSO, checked at {self.whoami_url})"

    @property
    def cookie_path(self) -> str:
        return self.prefix or "/"

    # -- request check -------------------------------------------------

    def check(self, client_ip: str, cookie_header: str | None) -> int:
        """200 to let the request through, else 401 or 503."""
        if not self.enabled or is_loopback(client_ip):
            return 200
        if not self.owner:
            return 503
        now = time.time()
        with self._lock:
            for value in cookie_values(cookie_header, GATE_COOKIE):
                expires = self._sessions.get(_hash(value))
                if expires and expires > now:
                    return 200
        unavailable = False
        for value in reversed(cookie_values(cookie_header, COOKIE_NAME)):
            verdict = self._check_sso(value)
            if verdict == 200:
                return 200
            unavailable = unavailable or verdict == 503
        return 503 if unavailable else 401

    def _check_sso(self, value: str) -> int:
        key = _hash(value)
        cached = self._cached(key)
        if cached is not None:
            return 200 if cached else 401
        with self._key_lock(key):
            cached = self._cached(key)
            if cached is not None:
                return 200 if cached else 401
            verdict = self._whoami({"Cookie": f"{COOKIE_NAME}={value}"})
            if verdict is None:
                return 503
            now = time.monotonic()
            with self._lock:
                self._cache[key] = (now + (ALLOW_TTL_S if verdict else DENY_TTL_S), verdict)
                if len(self._cache) > 4096:
                    self._cache = {k: v for k, v in self._cache.items() if v[0] > now}
            return 200 if verdict else 401

    def _cached(self, key: str) -> bool | None:
        with self._lock:
            hit = self._cache.get(key)
        if hit and hit[0] > time.monotonic():
            return hit[1]
        return None

    def _key_lock(self, key: str) -> threading.Lock:
        with self._lock:
            return self._locks.setdefault(key, threading.Lock())

    def _whoami(self, headers: dict[str, str]) -> bool | None:
        """True: the owner's login. False: not. None: whoami unusable."""
        req = urllib.request.Request(self.whoami_url, headers=headers, method="GET")
        try:
            with self._opener.open(req, timeout=WHOAMI_TIMEOUT_S) as resp:
                status, location = resp.status, resp.headers.get("Location")
        except urllib.error.HTTPError as err:
            status, location = err.code, err.headers.get("Location") if err.headers else None
        except (OSError, ValueError) as exc:
            sys.stderr.write(f"owner gate: whoami unreachable ({type(exc).__name__})\n")
            return None
        if status in (302, 303) and location:
            path = urlsplit(location).path.rstrip("/")
            return path == f"/ac/users/{self.owner}"
        if status >= 500:
            sys.stderr.write(f"owner gate: whoami answered {status}\n")
            return None
        return False

    # -- login form ----------------------------------------------------

    def login(self, username: str, password: str) -> tuple[int, str | None, str]:
        """(status, gate cookie value or None, message for the form).

        200 with a fresh cookie value when CADC confirms the owner's password.
        """
        if not self.enabled or not self.owner:
            return 503, None, "This session cannot check logins."
        username = username.strip()
        if username.lower() != self.owner.lower():
            sys.stderr.write("owner gate: login refused (not the session owner)\n")
            return 403, None, f"This session belongs to another CANFAR user. Log in as {self.owner}."
        if not password:
            return 401, None, "Enter your CANFAR password."
        now = time.monotonic()
        with self._lock:
            while self._failures and self._failures[0] < now - FAILURE_WINDOW_S:
                self._failures.popleft()
            if len(self._failures) >= MAX_FAILURES:
                sys.stderr.write("owner gate: login refused (too many failed attempts)\n")
                return 429, None, "Too many failed attempts. Wait a few minutes, then try again."
        token, status = self._cadc_login(self.owner, password)
        if token is None:
            if status in (401, 403):
                with self._lock:
                    self._failures.append(time.monotonic())
                sys.stderr.write(f"owner gate: login failed (CADC answered {status})\n")
                return 401, None, "Wrong username or password."
            if status == 503:
                return 503, None, "CANFAR's login service is not answering. Try again in a minute."
            sys.stderr.write(f"owner gate: login failed (unexpected CADC answer {status})\n")
            return 502, None, f"CANFAR's login service gave an unexpected answer ({status})."
        verdict = self._whoami({"Authorization": f"Bearer {token}"})
        if verdict is None:
            return 503, None, "CANFAR's login service is not answering. Try again in a minute."
        if not verdict:
            sys.stderr.write("owner gate: login failed (whoami did not confirm the owner)\n")
            return 401, None, "CANFAR did not confirm this login."
        value = secrets.token_urlsafe(32)
        now_wall = time.time()
        with self._lock:
            self._sessions = {k: v for k, v in self._sessions.items() if v > now_wall}
            self._sessions[_hash(value)] = now_wall + SESSION_TTL_S
        sys.stderr.write("owner gate: login ok\n")
        return 200, value, ""

    def logout(self, cookie_header: str | None) -> None:
        with self._lock:
            for value in cookie_values(cookie_header, GATE_COOKIE):
                self._sessions.pop(_hash(value), None)

    def _cadc_login(self, username: str, password: str) -> tuple[str | None, int]:
        """(token, status) from CADC's login service; status 503 when unusable."""
        body = urlencode({"username": username, "password": password}).encode()
        req = urllib.request.Request(
            self.login_url,
            data=body,
            method="POST",
            headers={"Content-Type": "application/x-www-form-urlencoded"},
        )
        try:
            with self._opener.open(req, timeout=LOGIN_TIMEOUT_S) as resp:
                status, text = resp.status, resp.read(65536).decode("ascii", "replace").strip()
        except urllib.error.HTTPError as err:
            status, text = err.code, ""
        except (OSError, ValueError) as exc:
            sys.stderr.write(f"owner gate: login service unreachable ({type(exc).__name__})\n")
            return None, 503
        if status >= 500:
            sys.stderr.write(f"owner gate: login service answered {status}\n")
            return None, 503
        if status == 200:
            if text and re.fullmatch(r"[\x21-\x7e]{1,8192}", text):
                return text, 200
            return None, 0  # 200 without a usable token
        return None, status

    def safe_next(self, target: str | None) -> str:
        """Where to go after logging in: a path inside this session only."""
        home = f"{self.prefix}/"
        if not target or not target.startswith("/") or target.startswith("//"):
            return home
        if "\\" in target or any(ord(c) < 0x21 or ord(c) == 0x7F for c in target):
            return home
        path = urlsplit(target).path
        if self.prefix and not (path == self.prefix or path.startswith(self.prefix + "/")):
            return home
        if path.endswith((LOGIN_SUFFIX, LOGOUT_SUFFIX)):
            return home
        return target

    def login_page(self, message: str = "", next_path: str | None = None) -> bytes:
        owner = html.escape(self.owner or "", quote=True)
        action = html.escape(f"{self.prefix}{LOGIN_SUFFIX}", quote=True)
        nxt = html.escape(self.safe_next(next_path), quote=True)
        err = f'<p class="err" role="alert">{html.escape(message)}</p>' if message else ""
        return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Log in to CANFAR</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<style>{_STYLE}</style></head><body>
<h1>Log in to CANFAR</h1>
<p>This session only opens for its owner.</p>
{err}<form method="post" action="{action}">
<input type="hidden" name="next" value="{nxt}">
<label for="u">CANFAR username</label>
<input id="u" name="username" value="{owner}" autocomplete="username" required>
<label for="p">Password</label>
<input id="p" name="password" type="password" autocomplete="current-password" required autofocus>
<button type="submit">Log in</button>
</form>
<p class="note">Your password goes only to CANFAR's login service and is not stored.
This browser stays logged in to this session for 7 days.
<a href="{PORTAL_URL}">CANFAR Science Portal</a></p>
</body></html>
""".encode()


def _send(
    handler: Any, status: int, body: bytes, ctype: str, extra: list[tuple[str, str]] | None = None
) -> None:
    handler.send_response(status)
    handler.send_header("Content-Type", ctype)
    handler.send_header("Content-Length", str(len(body)))
    handler.send_header("Cache-Control", "no-store")
    handler.send_header("X-Frame-Options", "DENY")
    for name, value in extra or []:
        handler.send_header(name, value)
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.close_connection = True
    if handler.command != "HEAD":
        handler.wfile.write(body)


def gate_cookie_header(gate: OwnerGate, value: str, secure: bool, max_age: int = SESSION_TTL_S) -> str:
    attrs = [f"{GATE_COOKIE}={value}", f"Path={gate.cookie_path}", f"Max-Age={max_age}",
             "HttpOnly", "SameSite=Lax"]
    if secure:
        attrs.append("Secure")
    return "; ".join(attrs)


def _is_https(headers: Any) -> bool:
    return (headers.get("X-Forwarded-Proto") or "").split(",")[0].strip().lower() == "https"


def _same_origin(headers: Any) -> bool:
    """False when a browser says the form was posted from another site."""
    origin = headers.get("Origin")
    if not origin or origin == "null":
        return (headers.get("Sec-Fetch-Site") or "same-origin") in ("same-origin", "none")
    host = headers.get("X-Forwarded-Host") or headers.get("Host") or ""
    return urlsplit(origin).netloc.lower() == host.split(",")[0].strip().lower()


def _handle_login(handler: Any, gate: OwnerGate) -> None:
    html_type = "text/html; charset=utf-8"
    if handler.command in ("GET", "HEAD"):
        query = parse_qs(urlsplit(handler.path).query)
        _send(handler, 200, gate.login_page("", (query.get("next") or [None])[0]), html_type)
        return
    if handler.command != "POST":
        _send(handler, 405, b"", "text/plain", [("Allow", "GET, POST")])
        return
    try:
        length = int(handler.headers.get("Content-Length") or 0)
    except ValueError:
        length = -1
    if length < 0 or length > MAX_FORM_BYTES:
        _send(handler, 413, b"", "text/plain")
        return
    form = parse_qs(handler.rfile.read(length).decode("utf-8", "replace"), keep_blank_values=True)
    field = lambda k: (form.get(k) or [""])[0]  # noqa: E731
    if not _same_origin(handler.headers):
        _send(handler, 403, gate.login_page("Log in from this page.", field("next")), html_type)
        return
    status, value, message = gate.login(field("username"), field("password"))
    if status != 200 or value is None:
        _send(handler, status, gate.login_page(message, field("next")), html_type)
        return
    cookie = gate_cookie_header(gate, value, _is_https(handler.headers))
    _send(handler, 303, b"", "text/plain",
          [("Location", gate.safe_next(field("next"))), ("Set-Cookie", cookie)])


def guard(handler: Any, gate: OwnerGate) -> bool:
    """For a BaseHTTPRequestHandler: True to go on; else the reply is sent.

    Also removes the gate's cookies from the request's Cookie header so
    nothing behind the proxy sees the CANFAR login.
    """
    path = urlsplit(handler.path).path
    if path.endswith(HEALTH_SUFFIX) and handler.command in ("GET", "HEAD"):
        _send(handler, 200, b"ok\n", "text/plain; charset=utf-8")
        return False
    if gate.enabled and path.endswith(LOGIN_SUFFIX):
        _handle_login(handler, gate)
        return False
    if gate.enabled and path.endswith(LOGOUT_SUFFIX):
        gate.logout(handler.headers.get("Cookie"))
        clear = gate_cookie_header(gate, "", _is_https(handler.headers), max_age=0)
        _send(handler, 303, b"", "text/plain",
              [("Location", f"{gate.prefix}{LOGIN_SUFFIX}"), ("Set-Cookie", clear)])
        return False
    verdict = gate.check(handler.client_address[0], handler.headers.get("Cookie"))
    if verdict == 401:
        # Skaha's ingress may strip the session prefix; X-Replaced-Path keeps
        # the browser's path (safe_next validates either).
        nxt = (handler.headers.get("X-Replaced-Path") or handler.path) if handler.command == "GET" else None
        _send(handler, 401, gate.login_page("", nxt), "text/html; charset=utf-8")
        return False
    if verdict == 503:
        body = OWNER_UNKNOWN_HTML if gate.enabled and not gate.owner else UNAVAILABLE_HTML
        _send(handler, 503, body, "text/html; charset=utf-8")
        return False
    if "Cookie" in handler.headers:
        stripped = strip_sso_cookie(handler.headers.get("Cookie"))
        del handler.headers["Cookie"]
        if stripped:
            handler.headers["Cookie"] = stripped
    return True


__all__ = [
    "COOKIE_NAME",
    "GATE_COOKIE",
    "HEALTH_SUFFIX",
    "LOGIN_SUFFIX",
    "OwnerGate",
    "cookie_values",
    "guard",
    "is_loopback",
    "session_owner",
    "session_prefix",
    "sso_cookie",
    "strip_sso_cookie",
]
