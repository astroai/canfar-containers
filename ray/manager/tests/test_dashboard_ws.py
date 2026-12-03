"""Dashboard websocket proxy end to end against a local websocket server."""

from __future__ import annotations

import asyncio
import socket
import sys
import threading
from pathlib import Path

import pytest
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import auth

TOKEN = "ws-t0ken"
SEEN: list[dict[str, str]] = []


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


@pytest.fixture()
def upstream(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):  # noqa: ANN201
    from websockets.asyncio.server import serve

    monkeypatch.setenv("HOME", str(tmp_path))
    for var in (
        "RAY_AUTH_TOKEN",
        "RAY_AUTH_TOKEN_PATH",
        "RAY_MANAGER_AUTH",
        "RAY_MANAGER_API_SECRET",
    ):
        monkeypatch.delenv(var, raising=False)
    (tmp_path / ".ray").mkdir()
    (tmp_path / ".ray" / "auth_token").write_text(TOKEN)
    auth._cache.clear()
    port = _free_port()
    monkeypatch.setenv("RAY_DASHBOARD_PORT", str(port))
    SEEN.clear()
    loop = asyncio.new_event_loop()
    stop = asyncio.Event()
    started = threading.Event()

    async def handler(ws) -> None:  # noqa: ANN001
        SEEN.append(
            {k.lower(): v for k, v in ws.request.headers.raw_items()} | {"path": ws.request.path}
        )
        async for msg in ws:
            if msg == "close-me":
                await ws.close(code=4001, reason="bye")
                return
            await ws.send(msg if isinstance(msg, bytes) else f"echo:{msg}")

    async def main() -> None:
        async with serve(handler, "127.0.0.1", port):
            started.set()
            await stop.wait()

    thread = threading.Thread(target=loop.run_until_complete, args=(main(),), daemon=True)
    thread.start()
    started.wait(5)
    yield port
    loop.call_soon_threadsafe(stop.set)
    thread.join(5)


def test_ws_proxy_injects_token_and_drops_caller_credentials(upstream: int) -> None:
    import app as manager_app

    client = TestClient(manager_app.app)
    headers = {"Authorization": f"Bearer {TOKEN}", "Cookie": "astroai-ray-manager=zzz; other=1"}
    with client.websocket_connect("/dashboard/api/ws?x=1", headers=headers) as ws:
        ws.send_text("hi")
        assert ws.receive_text() == "echo:hi"
        ws.send_bytes(b"\x00\x01")
        assert ws.receive_bytes() == b"\x00\x01"
    seen = SEEN[0]
    assert seen["path"] == "/api/ws?x=1"
    assert seen["authorization"] == f"Bearer {TOKEN}"
    assert "cookie" not in seen


def test_ws_proxy_refuses_unauthenticated(upstream: int) -> None:
    import app as manager_app

    client = TestClient(manager_app.app)
    for headers in ({}, {"Authorization": "Bearer wrong"}, {"Cookie": "astroai-ray-manager=1.x"}):
        with pytest.raises(WebSocketDisconnect) as exc:
            with client.websocket_connect("/dashboard/api/ws", headers=headers) as ws:
                ws.receive_text()
        assert exc.value.code == 1008
    assert SEEN == []


def test_ws_proxy_closes_client_when_upstream_closes(upstream: int) -> None:
    import app as manager_app

    client = TestClient(manager_app.app)
    with client.websocket_connect(
        "/dashboard/api/ws", headers={"X-Ray-Authorization": f"Bearer {TOKEN}"}
    ) as ws:
        ws.send_text("close-me")
        with pytest.raises(WebSocketDisconnect) as exc:
            ws.receive_text()
    # The upstream close code reaches the client (not an abnormal 1006).
    assert exc.value.code == 4001
