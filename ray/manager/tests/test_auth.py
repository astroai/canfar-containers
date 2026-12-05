"""Manager API auth, dashboard proxy headers and autoscaler status view."""

from __future__ import annotations

import json
import sys
import time
from pathlib import Path

import pytest

MANAGER_DIR = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(MANAGER_DIR))

import auth
import autoscaler_view
import dashboard_proxy

TOKEN = "t0ken-abc"


@pytest.fixture()
def token_home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.delenv("RAY_AUTH_TOKEN", raising=False)
    monkeypatch.delenv("RAY_AUTH_TOKEN_PATH", raising=False)
    monkeypatch.delenv("RAY_MANAGER_AUTH", raising=False)
    monkeypatch.delenv("RAY_MANAGER_API_SECRET", raising=False)
    monkeypatch.delenv("RAY_AUTH_MODE", raising=False)
    (tmp_path / ".ray").mkdir()
    (tmp_path / ".ray" / "auth_token").write_text(TOKEN + "\n")
    auth._cache.clear()
    return tmp_path


def test_bearer_in_either_header(token_home: Path) -> None:
    assert auth.is_authenticated({"authorization": f"Bearer {TOKEN}"}, {})
    # canfar-lab sends the CANFAR token in Authorization and the Ray token here.
    assert auth.is_authenticated(
        {"authorization": "Bearer canfar-xyz", "x-ray-authorization": f"Bearer {TOKEN}"}, {}
    )
    assert not auth.is_authenticated({"authorization": "Bearer nope"}, {})
    assert not auth.is_authenticated({}, {})


def test_cookies(token_home: Path) -> None:
    assert auth.is_authenticated({}, {auth.RAY_COOKIE: TOKEN})
    assert auth.is_authenticated({}, {auth.SESSION_COOKIE: auth.session_cookie_value(TOKEN)})
    assert not auth.is_authenticated({}, {auth.SESSION_COOKIE: TOKEN})


def test_secret_and_fail_closed(token_home: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("RAY_MANAGER_API_SECRET", "s3cret")
    assert auth.is_authenticated({"authorization": "Bearer s3cret"}, {})
    (token_home / ".ray" / "auth_token").unlink()
    monkeypatch.delenv("RAY_MANAGER_API_SECRET")
    auth._cache.clear()
    assert not auth.is_authenticated({"authorization": "Bearer "}, {})
    monkeypatch.setenv("RAY_MANAGER_AUTH", "off")
    assert auth.is_authenticated({}, {})


def test_open_paths() -> None:
    assert not auth.needs_auth("/healthz") and not auth.needs_auth("/readyz")
    assert auth.needs_auth("/api/v1/status") and auth.needs_auth("/dashboard/api/jobs/")
    assert auth.needs_auth("/actions/stop-cluster")


def test_proxy_replaces_caller_credentials(token_home: Path) -> None:
    headers = dashboard_proxy._filter_request_headers(
        [
            ("Authorization", "Bearer canfar-xyz"),
            ("X-Ray-Authorization", f"Bearer {TOKEN}"),
            ("Cookie", "astroai-ray-manager=abc"),
            ("Accept", "application/json"),
            ("Host", "x"),
        ]
    )
    assert headers == {"Accept": "application/json", "Authorization": f"Bearer {TOKEN}"}


def test_no_upstream_token_when_the_head_has_auth_disabled(
    token_home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    # Ray 2.61: a head started without token auth rejects requests that carry one.
    monkeypatch.setenv("RAY_AUTH_MODE", "disabled")
    assert auth.upstream_auth_headers() == {}
    assert "Authorization" not in dashboard_proxy._filter_request_headers([("Accept", "*/*")])
    monkeypatch.setenv("RAY_AUTH_MODE", "token")
    assert auth.upstream_auth_headers() == {"Authorization": f"Bearer {TOKEN}"}


def test_upstream_maps_wildcard_host(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("RAY_DASHBOARD_HOST", "0.0.0.0")
    assert dashboard_proxy.dashboard_upstream() == "http://127.0.0.1:8265"


def _write_status(home: Path, cluster: str, **extra: object) -> None:
    path = home / ".canfar/lab/ray/clusters" / cluster / "autoscaler-status.json"
    path.parent.mkdir(parents=True)
    payload = {
        "cluster": cluster,
        "updated_at": time.time() - 10,
        "list_error": None,
        "pools": {
            "cpu-io": {
                "shape": "flexible 4c/16G",
                "max_workers": 8,
                "running": 2,
                "starting": 1,
                "pending": 1,
                "pending_ages_s": [95],
                "launched_total": 4,
                "failed_total": 1,
                "oom_kills": 1,
                "backoff_s": 40,
                "last_error": "HTTP 400: <b>bad</b>",
            },
            "mem-xl": {"shape": "fixed 8c/64G", "max_workers": 2, "pending_ages_s": []},
        },
        **extra,
    }
    path.write_text(json.dumps(payload))


def test_autoscaler_summary_and_html(token_home: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("RAY_AUTOSCALING_ENABLED", "1")
    _write_status(token_home, "default")
    status = autoscaler_view.read_status("default")
    assert status is not None and not status["stale"] and status["age_s"] >= 9
    summary = autoscaler_view.summary(status)
    assert summary["running"] == 2 and summary["oom_kills"] == 1
    assert summary["oldest_pending_s"] == 95
    assert summary["errors"] == [{"pool": "cpu-io", "error": "HTTP 400: <b>bad</b>"}]
    page = autoscaler_view.pools_html(status)
    assert "cpu-io" in page and "backoff 40s" in page and "&lt;b&gt;bad" in page
    assert "<b>bad" not in page


def test_autoscaler_status_missing_or_stale(
    token_home: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.delenv("RAY_AUTOSCALING_ENABLED", raising=False)
    assert autoscaler_view.read_status("none") is None
    assert autoscaler_view.summary(None) == {"enabled": False, "available": False}
    assert "off" in autoscaler_view.pools_html(None)
    _write_status(token_home, "old", updated_at=time.time() - 3600)
    status = autoscaler_view.read_status("old")
    assert status is not None and status["stale"]
    assert "old: is the autoscaler running" in autoscaler_view.pools_html(status)


def test_gc_once_tolerates_missing_or_failing(monkeypatch: pytest.MonkeyPatch) -> None:
    import types

    calls: list[tuple] = []

    def fake_gc(ops, cluster=None):  # noqa: ANN001
        calls.append((ops, cluster))
        return ["s1"]

    mod = types.ModuleType("canfar_workload.autoscaler")
    mod.gc_autoscaler_sessions = fake_gc
    monkeypatch.setitem(sys.modules, "canfar_workload.autoscaler", mod)
    assert autoscaler_view._gc_once("ops", "c1") == ["s1"]
    assert calls == [("ops", "c1")]

    def broken(ops, cluster=None):  # noqa: ANN001
        raise RuntimeError("skaha down")

    mod.gc_autoscaler_sessions = broken
    assert autoscaler_view._gc_once("ops", "c1") == []


def test_app_routes_require_auth(token_home: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    from fastapi.testclient import TestClient

    import app as manager_app

    monkeypatch.setattr(manager_app, "head_ready", lambda timeout=2.0: False)
    client = TestClient(manager_app.app)  # no lifespan: no Ray head is started
    assert client.get("/healthz").status_code == 200
    assert client.get("/readyz").status_code == 503
    for method, path in [
        ("post", "/api/v1/cluster/stop"),
        ("post", "/api/v1/workers/destroy-all"),
        ("delete", "/api/v1/workers/abc"),
        ("post", "/actions/stop-cluster"),
        ("get", "/api/v1/status"),
        ("get", "/dashboard/api/jobs/"),
    ]:
        resp = getattr(client, method)(path)
        assert resp.status_code == 401, (method, path)
    page = client.get("/", headers={"accept": "text/html"})
    assert page.status_code == 401 and "Ray token" in page.text
    bad = client.post("/login", data={"token": "wrong"})
    assert bad.status_code == 401
    good = client.post("/login", data={"token": TOKEN}, follow_redirects=False)
    assert good.status_code == 303
    cookie = good.cookies.get(auth.SESSION_COOKIE)
    assert cookie and TOKEN not in cookie
    assert "httponly" in good.headers["set-cookie"].lower()
    assert "samesite=strict" in good.headers["set-cookie"].lower()


def test_session_cookie_expires_server_side(token_home: Path) -> None:
    now = time.time()
    fresh = auth.session_cookie_value(TOKEN, now=now)
    assert TOKEN not in fresh
    assert auth.is_authenticated({}, {auth.SESSION_COOKIE: fresh})
    old = auth.session_cookie_value(TOKEN, now=now - auth.SESSION_TTL_S - 1)
    assert not auth.is_authenticated({}, {auth.SESSION_COOKIE: old})
    # A forged far-future expiry does not verify (MAC covers the expiry).
    exp, _, mac = fresh.partition(".")
    assert not auth.is_authenticated({}, {auth.SESSION_COOKIE: f"{int(exp) + 10**6}.{mac}"})
    # Rotating the token invalidates every cookie.
    (token_home / ".ray" / "auth_token").write_text("rotated\n")
    auth._cache.clear()
    assert not auth.is_authenticated({}, {auth.SESSION_COOKIE: fresh})


def test_non_ascii_credentials_are_refused_not_500(token_home: Path) -> None:
    # Servers decode headers as latin-1; compare_digest on non-ASCII str raises.
    assert not auth.is_authenticated({"authorization": "Bearer caf\xe9"}, {})
    assert not auth.is_authenticated({}, {auth.SESSION_COOKIE: "caf\xe9"})
    assert not auth.is_authenticated({}, {auth.SESSION_COOKIE: "1.caf\xe9"})
    assert not auth.is_authenticated({}, {auth.RAY_COOKIE: "caf\xe9"})
    assert not auth.check_credentials("caf\xe9")


def test_gc_once_never_drops_the_cluster_scope(monkeypatch: pytest.MonkeyPatch) -> None:
    import types

    calls: list[tuple] = []

    def gc(ops, cluster=None):  # noqa: ANN001
        calls.append((ops, cluster))
        if cluster is not None:
            raise TypeError("bug inside the provider")
        return ["every-cluster"]

    mod = types.ModuleType("canfar_workload.autoscaler")
    mod.gc_autoscaler_sessions = gc
    monkeypatch.setitem(sys.modules, "canfar_workload.autoscaler", mod)
    assert autoscaler_view._gc_once("ops", "c1") == []
    assert calls == [("ops", "c1")]
