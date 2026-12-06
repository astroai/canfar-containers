"""Authentication for the manager API, UI actions and the dashboard proxy.

The manager is reachable through the CANFAR session URL (contributed mode) or
directly on the head pod's IP (headless mode). Anything that changes the
cluster, and the dashboard proxy (which adds the Ray token upstream), needs
the caller to prove it holds the cluster's Ray token, or a per-manager secret
(``RAY_MANAGER_API_SECRET``):

* ``Authorization: Bearer <token>`` or ``X-Ray-Authorization: Bearer <token>``
  (canfar-lab clients send the second one when ``Authorization`` carries a
  CANFAR token for the Skaha proxy);
* Ray's own ``ray-authentication-token`` cookie;
* the UI session cookie set by ``POST /login`` (an expiry plus an HMAC of it
  keyed by the token, so the token itself is never stored in the browser by
  us; the server rejects it after ``SESSION_TTL_S`` or a token rotation).

Reads (GET, HEAD, OPTIONS) accept any of these. Changes (POST, PUT, PATCH,
DELETE, including through the dashboard proxy) need the token or secret in a
header: a contributed manager shares the origin workloads.canfar.net with every
other contributed session, so a page from another session is same-origin and
its requests carry our cookie. Browsers never add an Authorization header on
their own, so a header proves the caller holds the token. The UI keeps the
token in page memory after sign-in to send that header.

``RAY_MANAGER_AUTH=off`` disables the check (local tests only). With no token
and no secret the manager fails closed.
"""

from __future__ import annotations

import hashlib
import hmac
import os
import time
from collections.abc import Mapping
from pathlib import Path

SESSION_COOKIE = "astroai-ray-manager"
RAY_COOKIE = "ray-authentication-token"
# Paths that never need auth (liveness probes and the login form itself).
OPEN_PATHS = frozenset({"/healthz", "/readyz", "/login", "/logout"})
# Methods a same-origin page may make with the cookie alone (they only read).
SAFE_METHODS = frozenset({"GET", "HEAD", "OPTIONS"})

# UI session lifetime. The expiry is inside the signed cookie value, so an
# old or copied cookie stops working on the server, not only in the browser.
SESSION_TTL_S = 12 * 3600

_cache: dict[str, tuple[float, str]] = {}


def auth_disabled() -> bool:
    return os.environ.get("RAY_MANAGER_AUTH", "").strip().lower() in {"off", "0", "false", "no"}


def token_path() -> Path:
    raw = os.environ.get("RAY_AUTH_TOKEN_PATH", "").strip()
    return Path(raw).expanduser() if raw else Path.home() / ".ray" / "auth_token"


def ray_token() -> str | None:
    """The cluster's Ray token (env wins, else the token file; cached by mtime)."""
    env = os.environ.get("RAY_AUTH_TOKEN", "").strip()
    if env:
        return env
    path = token_path()
    try:
        mtime = path.stat().st_mtime
    except OSError:
        return None
    cached = _cache.get(str(path))
    if cached and cached[0] == mtime:
        return cached[1]
    try:
        value = path.read_text(encoding="utf-8").strip()
    except OSError:
        return None
    if not value:
        return None
    _cache[str(path)] = (mtime, value)
    return value


def manager_secret() -> str | None:
    value = os.environ.get("RAY_MANAGER_API_SECRET", "").strip()
    return value or None


def _secrets() -> list[str]:
    return [s for s in (ray_token(), manager_secret()) if s]


def _bearer(value: str | None) -> str:
    value = (value or "").strip()
    if value[:7].lower() == "bearer ":
        return value[7:].strip()
    return value


def _matches(candidate: str, secrets: list[str]) -> bool:
    if not candidate:
        return False
    # Compare bytes: compare_digest raises TypeError on non-ASCII str, which a
    # caller can send in a header or cookie (latin-1 decoded by the server).
    return any(hmac.compare_digest(candidate.encode(), s.encode()) for s in secrets)


def _session_mac(secret: str, expires: int) -> str:
    msg = f"astroai-ray-manager-ui:{expires}".encode()
    return hmac.new(secret.encode(), msg, hashlib.sha256).hexdigest()


def session_cookie_value(secret: str, *, now: float | None = None) -> str:
    """``<expiry>.<HMAC(secret, expiry)>``: never the token itself."""
    expires = int((time.time() if now is None else now) + SESSION_TTL_S)
    return f"{expires}.{_session_mac(secret, expires)}"


def _session_valid(value: str, secrets: list[str], *, now: float | None = None) -> bool:
    exp_raw, _, mac = (value or "").partition(".")
    if not exp_raw.isascii() or not exp_raw.isdigit() or not mac:
        return False
    expires = int(exp_raw)
    now = time.time() if now is None else now
    if expires <= now or expires > now + SESSION_TTL_S + 60:
        return False
    return any(
        hmac.compare_digest(mac.encode(), _session_mac(s, expires).encode()) for s in secrets
    )


def check_credentials(secret: str) -> bool:
    """True when *secret* (typed into the login form) is the token or secret."""
    return _matches(secret.strip(), _secrets())


def header_authenticated(headers: Mapping[str, str]) -> bool:
    """True when a header carries the token or secret (cookies do not count)."""
    if auth_disabled():
        return True
    secrets = _secrets()
    if not secrets:
        return False
    return any(
        _matches(_bearer(headers.get(name)), secrets)
        for name in ("x-ray-authorization", "authorization")
    )


def cookie_authenticated(cookies: Mapping[str, str]) -> bool:
    secrets = _secrets()
    if not secrets:
        return False
    if _matches(cookies.get(RAY_COOKIE, ""), secrets):
        return True
    return _session_valid(cookies.get(SESSION_COOKIE, ""), secrets)


def is_authenticated(headers: Mapping[str, str], cookies: Mapping[str, str]) -> bool:
    """Header or cookie: enough for reads (see :func:`check_request`)."""
    return header_authenticated(headers) or cookie_authenticated(cookies)


def check_request(method: str, headers: Mapping[str, str], cookies: Mapping[str, str]) -> str:
    """``"ok"``, ``"header-required"`` (cookie only, on a change) or ``"denied"``."""
    if header_authenticated(headers):
        return "ok"
    if not cookie_authenticated(cookies):
        return "denied"
    return "ok" if method.upper() in SAFE_METHODS else "header-required"


def upstream_auth_headers() -> dict[str, str]:
    """Headers the proxy sends to the Ray dashboard on an authenticated call.

    None when the head runs without token auth (RAY_AUTH_MODE other than
    ``token``): Ray 2.61 rejects a token sent to a head with auth disabled,
    and a token file left in ~/.ray from an earlier cluster would do that.
    """
    if os.environ.get("RAY_AUTH_MODE", "token").strip().lower() != "token":
        return {}
    token = ray_token()
    return {"Authorization": f"Bearer {token}"} if token else {}


def needs_auth(path: str) -> bool:
    return path not in OPEN_PATHS
