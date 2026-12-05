"""Autoscaler observability for the manager: status file, periodic GC, HTML.

The CANFAR node provider (``canfar_workload.autoscaler``) runs inside Ray's
autoscaler process and writes ``autoscaler-status.json`` next to the cluster
config on /arc. The manager only reads that file, so it keeps working with
older ``canfar-lab`` releases (the manager unit tests install one from PyPI).
"""

from __future__ import annotations

import html
import json
import logging
import os
import threading
import time
from pathlib import Path
from typing import Any

logger = logging.getLogger(__name__)

GC_INTERVAL_S = 300
STALE_AFTER_S = 180


def cluster_dir(cluster_id: str) -> Path:
    return Path.home() / ".canfar" / "lab" / "ray" / "clusters" / cluster_id


def status_path(cluster_id: str) -> Path:
    return cluster_dir(cluster_id) / "autoscaler-status.json"


def autoscaling_enabled() -> bool:
    return os.environ.get("RAY_AUTOSCALING_ENABLED", "0") == "1"


def read_status(cluster_id: str, *, now: float | None = None) -> dict[str, Any] | None:
    """The provider's last status, with ``age_s`` and ``stale`` added."""
    path = status_path(cluster_id)
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    now = time.time() if now is None else now
    try:
        age = max(0.0, now - float(data.get("updated_at") or path.stat().st_mtime))
    except (OSError, TypeError, ValueError):
        age = None
    data["age_s"] = None if age is None else int(age)
    data["stale"] = age is not None and age > STALE_AFTER_S
    return data


def summary(status: dict[str, Any] | None) -> dict[str, Any]:
    """Cluster-wide counts for the status payload and the UI cards."""
    if not status:
        return {"enabled": autoscaling_enabled(), "available": False}
    pools = status.get("pools") or {}
    keys = ("running", "starting", "pending", "launched_total", "failed_total", "oom_kills")
    totals = {k: sum(int((p or {}).get(k) or 0) for p in pools.values()) for k in keys}
    oldest = max(
        (max(p.get("pending_ages_s") or [0]) for p in pools.values() if p), default=0
    )
    errors = [
        {"pool": name, "error": p.get("last_error")}
        for name, p in pools.items()
        if p and p.get("last_error")
    ]
    return {
        "enabled": autoscaling_enabled(),
        "available": True,
        "stale": bool(status.get("stale")),
        "age_s": status.get("age_s"),
        "list_error": status.get("list_error"),
        "oldest_pending_s": oldest,
        "errors": errors,
        **totals,
    }


def _fmt_age(seconds: Any) -> str:
    try:
        s = int(seconds)
    except (TypeError, ValueError):
        return "—"
    if s < 120:
        return f"{s}s"
    if s < 7200:
        return f"{s // 60}m"
    return f"{s // 3600}h"


def pools_html(status: dict[str, Any] | None) -> str:
    """A table of pools: shape, running/starting/pending, failures, last error."""
    if not autoscaling_enabled() and not status:
        return '<p class="muted">Ray autoscaling is off for this manager.</p>'
    if not status:
        return (
            '<p class="muted">Autoscaler has not reported yet '
            "(it writes its first status after Ray's first update).</p>"
        )
    rows = []
    for name, p in sorted((status.get("pools") or {}).items()):
        p = p or {}
        ages = p.get("pending_ages_s") or []
        pending = str(p.get("pending", 0))
        if ages:
            pending += f" (oldest {_fmt_age(max(ages))})"
        backoff = int(p.get("backoff_s") or 0)
        err = p.get("last_error") or ""
        err_cell = html.escape(str(err))[:300]
        if backoff:
            err_cell = f"<strong>backoff {_fmt_age(backoff)}</strong> {err_cell}"
        rows.append(
            "<tr>"
            f"<td><code>{html.escape(name)}</code></td>"
            f"<td>{html.escape(str(p.get('shape', '')))}</td>"
            f"<td>{p.get('running', 0)}/{p.get('max_workers', '?')}</td>"
            f"<td>{p.get('starting', 0)}</td>"
            f"<td>{pending}</td>"
            f"<td>{p.get('launched_total', 0)}</td>"
            f"<td>{p.get('failed_total', 0)}</td>"
            f"<td>{p.get('oom_kills', 0)}</td>"
            f"<td>{err_cell}</td>"
            "</tr>"
        )
    banner = ""
    if status.get("list_error"):
        banner += (
            '<p class="phase-bad">Skaha listing failed: '
            f"{html.escape(str(status['list_error']))[:300]}</p>"
        )
    if status.get("stale"):
        banner += (
            f'<p class="phase-busy">Status is {_fmt_age(status.get("age_s"))} old: '
            "is the autoscaler running?</p>"
        )
    return (
        banner
        + '<table id="pools-table"><thead><tr><th>Pool</th><th>Shape</th><th>Running</th>'
        "<th>Starting</th><th>Pending</th><th>Launched</th><th>Failed</th><th>OOM</th>"
        "<th>Last error</th></tr></thead><tbody>"
        + "".join(rows)
        + "</tbody></table>"
    )


def _gc_once(canfar: Any, cluster_id: str) -> list[str]:
    try:
        from canfar_workload.autoscaler import gc_autoscaler_sessions
    except ImportError:
        return []
    # Always scope to this cluster. Never retry without cluster_id: that
    # would collect every cluster's ray-as-* sessions of the user.
    try:
        deleted = gc_autoscaler_sessions(canfar, cluster_id)
    except Exception as exc:  # noqa: BLE001
        logger.warning("autoscaler GC failed: %s", exc)
        return []
    if deleted:
        logger.info("autoscaler GC removed %d finished ray-as-* sessions", len(deleted))
    return list(deleted or [])


def start_gc_loop(canfar: Any, cluster_id: str, interval_s: float = GC_INTERVAL_S) -> None:
    """Delete finished ``ray-as-*`` sessions of this cluster now and periodically."""
    if not autoscaling_enabled():
        return

    def _loop() -> None:
        while True:
            _gc_once(canfar, cluster_id)
            time.sleep(interval_s)

    threading.Thread(target=_loop, daemon=True, name="autoscaler-gc").start()
