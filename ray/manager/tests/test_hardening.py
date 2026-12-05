"""Contributed-mode hardening: header-only changes, no framing, no upstream cookies.

A contributed manager lives at workloads.canfar.net/session/contrib/<id>/, the
same origin as every other user's contributed session, so a page from another
session can make requests that carry our cookie. Changes must need the token
in a header; nothing may be framed; the proxied dashboard must not set Ray's
raw-token cookie.
"""

from __future__ import annotations

import json
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import auth
import ui

TOKEN = "hard3ned-t0ken"
SEEN: list[dict[str, str]] = []


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class _Upstream(BaseHTTPRequestHandler):
    """Stands in for the Ray dashboard: records requests, sets cookies and XFO."""

    def log_message(self, *_args: object) -> None:
        pass

    def _reply(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        SEEN.append(
            {k.lower(): v for k, v in self.headers.items()}
            | {"method": self.command, "path": self.path, "body": body.decode()}
        )
        out = json.dumps({"ok": True}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Set-Cookie", f"ray-authentication-token={TOKEN}; Path=/; HttpOnly")
        self.send_header("X-Frame-Options", "SAMEORIGIN")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    do_GET = do_POST = do_PUT = do_DELETE = _reply  # noqa: N815


@pytest.fixture()
def client(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):  # noqa: ANN201
    monkeypatch.setenv("HOME", str(tmp_path))
    for var in ("RAY_AUTH_TOKEN", "RAY_AUTH_TOKEN_PATH", "RAY_MANAGER_AUTH", "RAY_MANAGER_API_SECRET"):
        monkeypatch.delenv(var, raising=False)
    (tmp_path / ".ray").mkdir()
    (tmp_path / ".ray" / "auth_token").write_text(TOKEN + "\n")
    auth._cache.clear()
    port = _free_port()
    monkeypatch.setenv("RAY_DASHBOARD_PORT", str(port))
    server = ThreadingHTTPServer(("127.0.0.1", port), _Upstream)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    SEEN.clear()

    import app as manager_app

    monkeypatch.setattr(manager_app, "head_ready", lambda timeout=2.0: False)
    yield TestClient(manager_app.app)
    server.shutdown()
    server.server_close()


def _cookie() -> dict[str, str]:
    return {auth.SESSION_COOKIE: auth.session_cookie_value(TOKEN)}


def _assert_no_framing(resp) -> None:  # noqa: ANN001
    assert resp.headers.get("content-security-policy") == "frame-ancestors 'none'", resp.headers
    assert resp.headers.get_list("x-frame-options") == ["DENY"], resp.headers


# -- auth.check_request -------------------------------------------------------


@pytest.mark.parametrize("method", ["GET", "HEAD", "OPTIONS", "get"])
def test_cookie_allows_reads(client: TestClient, method: str) -> None:
    assert auth.check_request(method, {}, _cookie()) == "ok"
    assert auth.check_request(method, {}, {auth.RAY_COOKIE: TOKEN}) == "ok"


@pytest.mark.parametrize("method", ["POST", "PUT", "PATCH", "DELETE", "post"])
def test_cookie_alone_cannot_change(client: TestClient, method: str) -> None:
    assert auth.check_request(method, {}, _cookie()) == "header-required"
    assert auth.check_request(method, {}, {auth.RAY_COOKIE: TOKEN}) == "header-required"
    assert auth.check_request(method, {"x-ray-authorization": f"Bearer {TOKEN}"}, {}) == "ok"
    assert auth.check_request(method, {"authorization": f"Bearer {TOKEN}"}, _cookie()) == "ok"
    assert auth.check_request(method, {"authorization": "Bearer nope"}, {}) == "denied"
    assert auth.check_request(method, {}, {auth.SESSION_COOKIE: "1.bad"}) == "denied"


def test_auth_off_allows_changes(client: TestClient, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("RAY_MANAGER_AUTH", "off")
    assert auth.check_request("POST", {}, {}) == "ok"
    assert client.post("/api/v1/auth/check").status_code == 200


# -- manager routes ---------------------------------------------------------------

MUTATING = [
    ("post", "/api/v1/cluster/stop"),
    ("post", "/api/v1/cluster/reconcile"),
    ("post", "/api/v1/cluster/create"),
    ("post", "/api/v1/workers/launch"),
    ("post", "/api/v1/workers/destroy-all"),
    ("delete", "/api/v1/workers/abc"),
    ("post", "/actions/stop-cluster"),
    ("post", "/actions/create-cluster"),
    ("post", "/actions/retry-worker/abc"),
    ("post", "/api/v1/auth/check"),
    ("post", "/dashboard/api/jobs/"),
    ("put", "/dashboard/api/packages/gcs/x.zip"),
    ("delete", "/dashboard/api/jobs/raysubmit_1"),
]


@pytest.mark.parametrize(("method", "path"), MUTATING)
def test_mutating_routes_refuse_cookie_only(client: TestClient, method: str, path: str) -> None:
    for cookies in (_cookie(), {auth.RAY_COOKIE: TOKEN}):
        client.cookies.clear()
        for name, value in cookies.items():
            client.cookies.set(name, value)
        resp = getattr(client, method)(path)
        assert resp.status_code == 403, (method, path, resp.status_code)
        assert "X-Ray-Authorization" in resp.json()["detail"]
        _assert_no_framing(resp)
    client.cookies.clear()
    assert getattr(client, method)(path).status_code == 401
    assert SEEN == []  # nothing reached the Ray dashboard


def test_auth_check_needs_header(client: TestClient) -> None:
    assert client.post("/api/v1/auth/check").status_code == 401
    ok = client.post("/api/v1/auth/check", headers={"X-Ray-Authorization": f"Bearer {TOKEN}"})
    assert ok.status_code == 200 and ok.json() == {"ok": True}
    bad = client.post("/api/v1/auth/check", headers={"X-Ray-Authorization": "Bearer nope"})
    assert bad.status_code == 401


def test_proxied_dashboard_post_needs_header(client: TestClient) -> None:
    client.cookies.set(auth.SESSION_COOKIE, auth.session_cookie_value(TOKEN))
    assert client.post("/dashboard/api/jobs/", json={"entrypoint": "id"}).status_code == 403
    assert SEEN == []
    resp = client.post(
        "/dashboard/api/jobs/",
        json={"entrypoint": "id"},
        headers={"X-Ray-Authorization": f"Bearer {TOKEN}"},
    )
    assert resp.status_code == 200
    assert len(SEEN) == 1 and SEEN[0]["method"] == "POST" and SEEN[0]["path"] == "/api/jobs/"
    assert SEEN[0]["authorization"] == f"Bearer {TOKEN}"
    assert "cookie" not in SEEN[0] and "x-ray-authorization" not in SEEN[0]


def test_proxied_dashboard_read_with_cookie(client: TestClient) -> None:
    client.cookies.set(auth.SESSION_COOKIE, auth.session_cookie_value(TOKEN))
    resp = client.get("/dashboard/api/version?x=1")
    assert resp.status_code == 200 and resp.json() == {"ok": True}
    assert SEEN[0]["path"] == "/api/version?x=1"
    assert SEEN[0]["authorization"] == f"Bearer {TOKEN}" and "cookie" not in SEEN[0]
    # Ray's raw-token cookie (Path=/) never reaches the browser; framing is denied
    # even though the upstream allowed SAMEORIGIN.
    assert "set-cookie" not in resp.headers
    _assert_no_framing(resp)


@pytest.mark.parametrize(
    ("method", "path", "kwargs"),
    [
        ("get", "/healthz", {}),
        ("get", "/login", {}),
        ("get", "/", {"headers": {"accept": "text/html"}}),
        ("get", "/api/v1/status", {}),
        ("post", "/login", {"data": {"token": "wrong"}}),
        ("post", "/logout", {"follow_redirects": False}),
    ],
)
def test_every_response_denies_framing(
    client: TestClient, method: str, path: str, kwargs: dict
) -> None:
    _assert_no_framing(getattr(client, method)(path, **kwargs))


def test_login_and_logout_stay_open(client: TestClient) -> None:
    resp = client.post("/login", data={"token": TOKEN}, follow_redirects=False)
    assert resp.status_code == 303 and auth.SESSION_COOKIE in resp.cookies
    assert client.post("/logout", follow_redirects=False).status_code == 303


# -- the UI keeps the token in memory and sends it as a header -----------------


def test_ui_script_keeps_token_in_memory_only() -> None:
    js = ui.UI_AUTH_JS
    for forbidden in ("localStorage", "sessionStorage", "document.cookie", "indexedDB"):
        assert forbidden not in js
    assert '"X-Ray-Authorization": "Bearer " + token' in js
    assert "data-plain" in js and "data-login" in js and "data-unlock" in js


def test_index_has_unlock_bar_and_script(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    import app as manager_app

    monkeypatch.setattr(
        manager_app._canfar, "auth_status", lambda: SimpleNamespace(authenticated=False, idp=None)
    )
    monkeypatch.setattr(manager_app, "list_ray_nodes", list)
    monkeypatch.setattr(manager_app, "reconcile_cluster", lambda **_: None)
    monkeypatch.setattr(manager_app, "dashboard_ready", lambda: False)
    client.cookies.set(auth.SESSION_COOKIE, auth.session_cookie_value(TOKEN))
    page = client.get("/", headers={"accept": "text/html"})
    assert page.status_code == 200
    assert 'id="unlock-bar"' in page.text and "data-unlock" in page.text
    assert "/api/v1/auth/check" in page.text
    assert "<script data-mgr-auth>" in page.text
    assert 'data-plain><button class="btn" type="submit">Sign out' in page.text
    assert TOKEN not in page.text
    login = client.get("/login")
    assert "data-login" in login.text and "<script data-mgr-auth>" in login.text


def test_status_reports_why_nodes_are_unknown(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    from canfar_workload.canfar_ops import AuthStatus

    import app as manager_app

    monkeypatch.setattr(manager_app._canfar, "auth_status", lambda: AuthStatus(authenticated=False))
    monkeypatch.setattr(manager_app, "list_ray_nodes", list)
    monkeypatch.setattr(manager_app, "dashboard_ready", lambda: False)
    monkeypatch.setattr(manager_app, "_ray_nodes_error", lambda: "dashboard refused the Ray token")
    headers = {"Authorization": f"Bearer {TOKEN}"}
    body = client.get("/api/v1/status", headers=headers).json()
    assert body["ray_nodes_alive"] == 0
    assert body["ray_nodes_error"] == "dashboard refused the Ray token"
    monkeypatch.setattr(manager_app, "_ray_nodes_error", lambda: None)
    assert client.get("/api/v1/status", headers=headers).json()["ray_nodes_error"] is None


def test_headless_manager_has_no_ingress_prefix(
    client: TestClient, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Skaha sets skaha_sessionid in headless sessions too; the pod IP serves /."""
    monkeypatch.setenv("skaha_sessionid", "abc123")
    monkeypatch.setenv("RAY_MANAGER_MODE", "contributed")
    assert ui.public_path("/dashboard/") == "/session/contrib/abc123/dashboard/"
    monkeypatch.setenv("RAY_MANAGER_MODE", "headless")
    assert ui.public_prefix() == "" and ui.public_path("/dashboard/") == "/dashboard/"
    resp = client.post("/login", data={"token": TOKEN}, follow_redirects=False)
    assert resp.status_code == 303 and resp.headers["location"] == "/"
    assert "Path=/;" in resp.headers["set-cookie"] or resp.headers["set-cookie"].endswith("Path=/")
