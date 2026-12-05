"""Find the user's Ray head and reach it with the Ray token. Stdlib only.

``canfar lab cluster start`` writes ``~/.canfar/lab/ray/active`` (the cluster
name) and the manager writes ``clusters/<name>/head.json`` at boot::

    {"session_id": "...", "ip": "10.x.y.z", "port": 6379, "dashboard_port": 8265,
     "manager_port": 5000, "mode": "headless", "started": 1733000000}

and touches ``clusters/<name>/manager-heartbeat`` every 5 s. A headless
manager binds the dashboard (and Jobs API) to the pod IP; a contributed one
keeps it on 127.0.0.1 and serves it at ``/session/contrib/<id>/dashboard/``.

The token is ``RAY_AUTH_TOKEN``, else the file ``RAY_AUTH_TOKEN_PATH``, else
``~/.ray/auth_token`` (Ray's own order). Used by Studio's ``/ray/`` route and
the loopback Jobs relay for OpenResearch (orx-wire-compute.py).
"""

from __future__ import annotations

import hmac
import json
import os
import re
import time
from dataclasses import dataclass
from pathlib import Path

# Older managers used hyphenated ids ("mgr-<session>"); canfar-lab now writes
# [a-z][a-z0-9]{0,19}. Accept both, never a path.
_NAME_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,63}$")
DEFAULT_HEARTBEAT_TIMEOUT_S = 120
START_HINT = (
    "Start one with `canfar lab cluster start` in a terminal, "
    "or Start batch compute in the AstroAI hub."
)


def home() -> Path:
    return Path(os.environ.get("HOME") or str(Path.home()))


def ray_home() -> Path:
    return home() / ".canfar" / "lab" / "ray"


def active_cluster() -> str | None:
    try:
        name = (ray_home() / "active").read_text(encoding="utf-8").strip()
    except OSError:
        return None
    return name if _NAME_RE.match(name) else None


def read_token() -> str | None:
    value = os.environ.get("RAY_AUTH_TOKEN", "").strip()
    if value:
        return value
    raw = os.environ.get("RAY_AUTH_TOKEN_PATH", "").strip()
    path = Path(raw).expanduser() if raw else home() / ".ray" / "auth_token"
    try:
        return path.read_text(encoding="utf-8").strip() or None
    except OSError:
        return None


def bearer_matches(value: str | None, token: str | None) -> bool:
    """Constant-time ``Bearer <token>`` check (bytes: non-ASCII never raises)."""
    if not value or not token:
        return False
    value = value.strip()
    if value[:7].lower() == "bearer ":
        value = value[7:].strip()
    return hmac.compare_digest(value.encode("utf-8", "replace"), token.encode("utf-8"))


@dataclass(frozen=True)
class Head:
    cluster: str
    ip: str
    dashboard_port: int
    mode: str
    session_id: str
    heartbeat_age_s: float | None

    @property
    def dashboard_url(self) -> str:
        return f"http://{self.ip}:{self.dashboard_port}"


def resolve(*, cluster: str | None = None, now: float | None = None) -> tuple[Head | None, str]:
    """``(head, "")`` for a live manager, else ``(None|head, why)``.

    A contributed head is returned with a reason: its dashboard is only on
    the manager's session URL.
    """
    name = cluster or active_cluster()
    if not name:
        return None, f"No Ray cluster yet. {START_HINT}"
    cdir = ray_home() / "clusters" / name
    try:
        record = json.loads((cdir / "head.json").read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None, f"Cluster '{name}' has no running manager (no head.json). {START_HINT}"
    if not isinstance(record, dict):
        return None, f"Cluster '{name}': head.json is not a JSON object."
    ip = str(record.get("ip") or "").strip()
    if not re.fullmatch(r"[0-9a-fA-F.:]+", ip):
        return None, f"Cluster '{name}': head.json has no usable pod IP."
    try:
        port = int(record.get("dashboard_port") or 8265)
    except (TypeError, ValueError):
        port = 8265
    now = time.time() if now is None else now
    try:
        age: float | None = max(0.0, now - (cdir / "manager-heartbeat").stat().st_mtime)
    except OSError:
        age = None
    try:
        limit = float(os.environ.get("RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS") or 0)
    except ValueError:
        limit = 0.0
    limit = limit or DEFAULT_HEARTBEAT_TIMEOUT_S
    head = Head(
        cluster=name,
        ip=ip,
        dashboard_port=port,
        mode=str(record.get("mode") or "contributed"),
        session_id=str(record.get("session_id") or ""),
        heartbeat_age_s=age,
    )
    if age is None or age > limit:
        when = "never" if age is None else f"{int(age // 60)} min ago"
        return None, (
            f"The manager of cluster '{name}' is not running "
            f"(last heartbeat: {when}). {START_HINT}"
        )
    if head.mode != "headless":
        return head, (
            f"Cluster '{name}' has a contributed manager: its dashboard is on the "
            "manager's own session page."
        )
    return head, ""
