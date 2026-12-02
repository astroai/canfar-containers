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
* the UI session cookie set by ``POST /login`` (an HMAC of the token, so the
  token itself is never stored in the browser by us).

``RAY_MANAGER_AUTH=off`` disables the check (local tests only). With no token
and no secret the manager fails closed.
"""

from __future__ import annotations

import hashlib
import hmac
import os
from collections.abc import Mapping
from pathlib import Path

SESSION_COOKIE = "astroai-ray-manager"
RAY_COOKIE = "ray-authentication-token"
# Paths that never need auth (liveness probes and the login form itself).
OPEN_PATHS = frozenset({"/healthz", "/readyz", "/login", "/logout"})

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
    return any(hmac.compare_digest(candidate.encode(), s.encode()) for s in secrets)


def session_cookie_value(secret: str) -> str:
    return hmac.new(secret.encode(), b"astroai-ray-manager-ui", hashlib.sha256).hexdigest()


def check_credentials(secret: str) -> bool:
    """True when *secret* (typed into the login form) is the token or secret."""
    return _matches(secret.strip(), _secrets())


def is_authenticated(headers: Mapping[str, str], cookies: Mapping[str, str]) -> bool:
    if auth_disabled():
        return True
    secrets = _secrets()
    if not secrets:
        return False
    for name in ("x-ray-authorization", "authorization"):
        if _matches(_bearer(headers.get(name)), secrets):
            return True
    if _matches(cookies.get(RAY_COOKIE, ""), secrets):
        return True
    session = cookies.get(SESSION_COOKIE, "")
    return bool(session) and any(
        hmac.compare_digest(session, session_cookie_value(s)) for s in secrets
    )


def upstream_auth_headers() -> dict[str, str]:
    """Headers the proxy sends to the Ray dashboard on an authenticated call."""
    token = ray_token()
    return {"Authorization": f"Bearer {token}"} if token else {}


def needs_auth(path: str) -> bool:
    return path not in OPEN_PATHS
