"""Manager autoscaler GC against a mixed Skaha listing (real canfar-lab code).

Skipped with canfar-lab releases that have no autoscaler GC (0.9.0).
"""

from __future__ import annotations

import sys
from pathlib import Path
from typing import Any

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import autoscaler_view

autoscaler = pytest.importorskip("canfar_workload.autoscaler")
if not hasattr(autoscaler, "gc_autoscaler_sessions"):
    pytest.skip("canfar-lab without the autoscaler GC", allow_module_level=True)
from canfar_workload.canfar_ops import CanfarOps

STATUSES = [
    "Running",
    "Pending",
    "Failed",
    "Error",
    "Succeeded",
    "Completed",
    "Terminating",
    "Unknown",
]
NAMES = [
    "ray-as-c1-cpu-s0-1764720000000",
    "ray-as-c1-gpu-s1-1764720000001-r2",
    "ray-as-c10-cpu-s0-1764720000000",  # another cluster: c10
    "ray-as-c1x-cpu-s0-1764720000000",
    "ray-w-c1-26-12",  # fixed workers: the manager's own lifecycle
    "rayas-mgr-26-12-20261203000000",  # test harness sessions
    "ray-preflight-c1",
    "cfhtcast-mp22a26b-b017",
    "cfhtcast-ray-as-c1-cpu",
    "pensus-tile-04211",
    "pensus-assemble",
    "notebook-ray-as-c1",
]


class _FakeSession:
    def __init__(self, rows: list[dict[str, Any]], deleted: list[str]) -> None:
        self.rows = rows
        self.deleted = deleted

    def fetch(self, kind: str | None = None, **_: Any) -> list[dict[str, Any]]:
        return [r for r in self.rows if kind is None or r["type"] == kind]

    def destroy(self, session_id: str) -> dict[str, bool]:
        self.deleted.append(session_id)
        return {session_id: True}

    def info(self, session_id: str) -> list[dict[str, Any]]:
        return [r for r in self.rows if r["id"] == session_id]


@pytest.fixture()
def listing(monkeypatch: pytest.MonkeyPatch) -> tuple[CanfarOps, list[dict[str, Any]], list[str]]:
    rows = [
        {"id": f"{name}#{status}", "name": name, "status": status, "type": kind}
        for name in NAMES
        for status in STATUSES
        for kind in ("headless", "notebook")
    ]
    deleted: list[str] = []
    ops = CanfarOps()
    monkeypatch.setattr(ops, "_fresh_session", lambda: _FakeSession(rows, deleted))
    monkeypatch.setattr(autoscaler.time, "sleep", lambda _s: None)
    return ops, rows, deleted


def test_gc_deletes_only_finished_workers_of_this_cluster(listing) -> None:  # noqa: ANN001
    ops, _rows, deleted = listing
    autoscaler_view._gc_once(ops, "c1")
    names = {d.split("#")[0] for d in deleted}
    statuses = {d.split("#")[1] for d in deleted}
    assert names == {"ray-as-c1-cpu-s0-1764720000000", "ray-as-c1-gpu-s1-1764720000001-r2"}
    assert statuses <= {"Failed", "Error", "Succeeded", "Completed"}
    assert all(not d.startswith(("cfhtcast", "pensus", "rayas", "ray-w-")) for d in deleted)
    # Only headless sessions are listed, so a notebook with a matching name is safe.
    assert len(deleted) == 2 * 4
