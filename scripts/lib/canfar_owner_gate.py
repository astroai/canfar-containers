"""Owner gate for a contributed session's :5000 front (docs/SECURITY.md).

Skaha's ingress forwards anyone who knows the session URL, unauthenticated,
and other pods can reach the pod IP. So every request that does not come from
loopback must carry the CANFAR login cookie (``CADC_SSO``, set for
``.canfar.net`` by the CANFAR login) of the session owner. The cookie is
checked with CADC's whoami service: an authenticated call answers 302 to
``/ac/users/<username>``. Anything else is refused (fail closed).

* Owner: ``skaha_username`` (set by Skaha's launch template), else the
  ``/arc/home/<user>`` HOME it also sets. Unknown owner: every remote request
  gets 503.
* ``CANFAR_WHOAMI_URL`` overrides the whoami endpoint (tests use a stub).
* ``CANFAR_OWNER_GATE=off`` turns the gate off (local functional tests only;
  Skaha does not let users set env on contributed sessions).
* Verdicts are cached by the SHA-256 of the cookie value: allowed 5 min,
  refused 30 s; whoami errors are not cached. Cookie values are never logged.
* ``/_canfar/healthz`` answers ``ok`` without a cookie and reveals nothing
  (Skaha's probes are TCP; this is for people and tools).

Stdlib only. Used by studio-, openscience- and orx-canfar-proxy.py; the
terminal image's ghostty-web server has the same rules in
canfar-owner-gate.mjs.
"""

from __future__ import annotations

import hashlib
import ipaddress
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.request
from typing import Any
from urllib.parse import urlsplit

COOKIE_NAME = "CADC_SSO"
DEFAULT_WHOAMI_URL = "https://cadc-west-01.canfar.net/ac/whoami"
HEALTH_SUFFIX = "/_canfar/healthz"
PORTAL_URL = "https://www.canfar.net/science-portal"
ALLOW_TTL_S = 300.0
DENY_TTL_S = 30.0
WHOAMI_TIMEOUT_S = 10.0
_USER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._@-]{0,63}$")

LOGIN_HTML = f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Log in to CANFAR</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>body{{font-family:system-ui,sans-serif;max-width:36rem;margin:15vh auto;
padding:0 1rem;color:#222}}
a{{color:#0b5cad}}</style></head><body>
<h1>Log in to CANFAR, then reload</h1>
<p>This session only opens for its owner, logged in to CANFAR in this browser.</p>
<p><a href="{PORTAL_URL}">Open the CANFAR Science Portal</a> to log in, then reload this page.</p>
</body></html>
""".encode()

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


def is_loopback(addr: str) -> bool:
    try:
        ip = ipaddress.ip_address(addr)
    except ValueError:
        return False
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped
    return ip.is_loopback


def sso_cookie(cookie_header: str | None) -> str | None:
    """The CADC_SSO value from a Cookie header (last one wins), or None."""
    if not cookie_header:
        return None
    value = None
    for part in cookie_header.split(";"):
        name, sep, val = part.strip().partition("=")
        if sep and name.strip() == COOKIE_NAME and val.strip():
            value = val.strip()
    return value


def strip_sso_cookie(cookie_header: str | None) -> str | None:
    """The Cookie header without CADC_SSO (tools never see the CANFAR login)."""
    if not cookie_header:
        return cookie_header
    kept = [
        p.strip()
        for p in cookie_header.split(";")
        if p.strip() and p.strip().partition("=")[0].strip() != COOKIE_NAME
    ]
    return "; ".join(kept) or None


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
        enabled: bool | None = None,
        env: dict[str, str] | None = None,
    ) -> None:
        env = os.environ if env is None else env
        self.owner = owner if owner is not None else session_owner(env)
        self.whoami_url = whoami_url or env.get("CANFAR_WHOAMI_URL") or DEFAULT_WHOAMI_URL
        if enabled is None:
            enabled = (env.get("CANFAR_OWNER_GATE") or "").strip().lower() not in {
                "off", "0", "false", "no"
            }
        self.enabled = enabled
        self._cache: dict[str, tuple[float, bool]] = {}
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
        return f"owner gate: only {self.owner} (CADC_SSO checked at {self.whoami_url})"

    def check(self, client_ip: str, cookie_header: str | None) -> int:
        """200 to let the request through, else 401 or 503."""
        if not self.enabled or is_loopback(client_ip):
            return 200
        if not self.owner:
            return 503
        value = sso_cookie(cookie_header)
        if not value:
            return 401
        key = hashlib.sha256(value.encode("utf-8", "surrogateescape")).hexdigest()
        cached = self._cached(key)
        if cached is not None:
            return 200 if cached else 401
        with self._key_lock(key):
            cached = self._cached(key)
            if cached is not None:
                return 200 if cached else 401
            verdict = self._whoami(value)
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

    def _whoami(self, value: str) -> bool | None:
        """True: the owner's login. False: not. None: whoami unusable."""
        req = urllib.request.Request(
            self.whoami_url, headers={"Cookie": f"{COOKIE_NAME}={value}"}, method="GET"
        )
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


def _send(handler: Any, status: int, body: bytes, ctype: str) -> None:
    handler.send_response(status)
    handler.send_header("Content-Type", ctype)
    handler.send_header("Content-Length", str(len(body)))
    handler.send_header("Cache-Control", "no-store")
    handler.send_header("X-Frame-Options", "DENY")
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.close_connection = True
    if handler.command != "HEAD":
        handler.wfile.write(body)


def guard(handler: Any, gate: OwnerGate) -> bool:
    """For a BaseHTTPRequestHandler: True to go on; else the reply is sent.

    Also removes CADC_SSO from the request's Cookie header so nothing behind
    the proxy sees the CANFAR login.
    """
    path = urlsplit(handler.path).path
    if path.endswith(HEALTH_SUFFIX) and handler.command in ("GET", "HEAD"):
        _send(handler, 200, b"ok\n", "text/plain; charset=utf-8")
        return False
    verdict = gate.check(handler.client_address[0], handler.headers.get("Cookie"))
    if verdict == 401:
        _send(handler, 401, LOGIN_HTML, "text/html; charset=utf-8")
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
    "HEALTH_SUFFIX",
    "OwnerGate",
    "guard",
    "is_loopback",
    "session_owner",
    "sso_cookie",
    "strip_sso_cookie",
]
