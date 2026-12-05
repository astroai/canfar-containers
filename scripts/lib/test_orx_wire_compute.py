"""orx-wire-compute: headless discovery (head.json) and the loopback token relay.

orx calls the Ray Jobs API without a Ray token, so OpenResearch is wired to a
relay on 127.0.0.1 that adds it. Docker-free;
``python3 scripts/lib/test_orx_wire_compute.py``.
"""

from __future__ import annotations

import importlib.util
import json
import os
import socket
import tempfile
import threading
import time
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parent
HOME = Path(tempfile.mkdtemp())
TOKEN = "relay-t0ken"
SEEN: list[dict[str, str]] = []


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


HEAD_PORT, RELAY_PORT = _free_port(), _free_port()
os.environ.update(
    {
        "HOME": str(HOME),
        "XDG_CONFIG_HOME": str(HOME / ".config"),
        "ASTROAI_RAY_RELAY_PORT": str(RELAY_PORT),
        "PATH": "/nonexistent",  # never run a real `canfar ps`
    }
)
for var in (
    "RAY_AUTH_TOKEN",
    "RAY_AUTH_TOKEN_PATH",
    "CANFAR_TOKEN",
    "ASTROAI_RAY_JOBS_ADDRESS",
    "CANFAR_RAY_JOBS_ADDRESS",
):
    os.environ.pop(var, None)
_spec = importlib.util.spec_from_file_location("orx_wire_compute", ROOT / "orx-wire-compute.py")
assert _spec and _spec.loader
wire = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(wire)


class FakeHead(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a) -> None:
        pass

    def _reply(self) -> None:
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        SEEN.append(
            {k.lower(): v for k, v in self.headers.items()}
            | {"method": self.command, "path": self.path, "body": body.decode()}
        )
        out = json.dumps({"job_id": "raysubmit_1"}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Set-Cookie", f"ray-authentication-token={TOKEN}; Path=/")
        self.send_header("Content-Length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)

    do_GET = do_POST = do_PUT = do_DELETE = _reply  # noqa: N815


RAY = HOME / ".canfar" / "lab" / "ray"


def _cluster(*, mode: str = "headless", port: int = HEAD_PORT) -> None:
    cdir = RAY / "clusters" / "c1"
    cdir.mkdir(parents=True, exist_ok=True)
    (RAY / "active").write_text("c1\n")
    (cdir / "head.json").write_text(
        json.dumps({"ip": "127.0.0.1", "dashboard_port": port, "mode": mode, "session_id": "m1"})
    )
    (cdir / "manager-heartbeat").touch()
    (HOME / ".ray").mkdir(exist_ok=True)
    (HOME / ".ray" / "auth_token").write_text(TOKEN + "\n")


def _no_cluster() -> None:
    import shutil

    shutil.rmtree(HOME / ".canfar", ignore_errors=True)


def _relay(method: str, path: str, body: bytes | None = None, headers: dict | None = None):
    conn = HTTPConnection("127.0.0.1", RELAY_PORT, timeout=10)
    conn.request(method, path, body=body, headers=headers or {})
    resp = conn.getresponse()
    data = resp.read()
    conn.close()
    return resp, data


def test_headless_head_is_discovered_from_head_json() -> None:
    _no_cluster()
    assert wire.headless_jobs_address() == ""
    _cluster()
    assert wire.headless_jobs_address() == f"http://127.0.0.1:{HEAD_PORT}"
    assert wire.discover_jobs_address() == f"http://127.0.0.1:{HEAD_PORT}"
    _cluster(mode="contributed")
    assert wire.headless_jobs_address() == ""


def test_orx_is_wired_to_the_relay_when_the_cluster_needs_a_token() -> None:
    _cluster()
    jobs = f"http://127.0.0.1:{HEAD_PORT}"
    assert wire.relay_running()
    assert wire.orx_address(jobs) == f"http://127.0.0.1:{RELAY_PORT}"
    result = wire.wire_orx(jobs_address=jobs, make_default=True)
    ray_json = json.loads((HOME / ".config" / "openresearch" / "ray.json").read_text())
    assert ray_json["address"] == f"http://127.0.0.1:{RELAY_PORT}"
    assert result["jobs_address"] == jobs
    assert os.environ["CANFAR_RAY_JOBS_ADDRESS"] == jobs  # real address for Ray SDK clients
    assert TOKEN not in json.dumps(ray_json)  # never written to orx config
    (HOME / ".ray" / "auth_token").unlink()
    assert wire.orx_address(jobs) == jobs  # no token: no relay needed


def test_relay_adds_the_token_and_drops_caller_credentials() -> None:
    _cluster()
    SEEN.clear()
    body = json.dumps({"entrypoint": "python train.py"}).encode()
    resp, data = _relay(
        "POST",
        "/api/jobs/?x=1",
        body,
        {"Content-Type": "application/json", "Authorization": "Bearer other", "Cookie": "a=b"},
    )
    assert resp.status == 200 and json.loads(data) == {"job_id": "raysubmit_1"}
    seen = SEEN[-1]
    assert seen["path"] == "/api/jobs/?x=1" and seen["body"] == body.decode()
    assert seen["authorization"] == f"Bearer {TOKEN}"
    assert seen["x-ray-authorization"] == f"Bearer {TOKEN}"
    assert "cookie" not in seen and seen["host"] == f"127.0.0.1:{HEAD_PORT}"
    assert resp.getheader("Set-Cookie") is None


def test_relay_accepts_chunked_uploads() -> None:
    """orx PUTs the working_dir package; a chunked body is de-chunked upstream."""
    _cluster()
    SEEN.clear()
    sock = socket.create_connection(("127.0.0.1", RELAY_PORT), timeout=10)
    sock.sendall(
        b"PUT /api/packages/gcs/pkg.zip HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n"
        b"5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
    )
    data = b""
    deadline = time.time() + 5
    while b"raysubmit_1" not in data and time.time() < deadline:
        chunk = sock.recv(4096)
        if not chunk:
            break
        data += chunk
    sock.close()
    assert data.startswith(b"HTTP/1.1 200"), data
    assert SEEN[-1]["body"] == "hello world" and SEEN[-1]["method"] == "PUT"


def test_relay_follows_the_head_and_says_when_there_is_none() -> None:
    _no_cluster()
    resp, data = _relay("GET", "/api/version")
    assert resp.status == 503 and "canfar lab cluster start" in json.loads(data)["error"]
    _cluster(port=_free_port())
    resp, data = _relay("GET", "/api/version")
    assert resp.status == 502 and "not reachable" in json.loads(data)["error"]
    _cluster()
    resp, _ = _relay("GET", "/api/version")
    assert resp.status == 200


def test_manager_needs_a_ray_manager_image_when_the_row_has_one() -> None:
    studio = "images.canfar.net/astroai/studio:26.12"
    manager = "images.canfar.net/astroai/ray-manager:26.12"
    rows = [
        # A Studio session that shares a manager name is not the manager.
        {"name": "astroai-compute", "status": "Running", "image": studio},
        {"name": "ray-manager", "status": "Running", "imageName": studio},
        {"name": "anything", "status": "Running", "image": manager},
        {"name": "raymgr", "status": "Pending"},  # no image: the name decides
        {"name": "raymgr", "status": "Failed", "image": manager},
    ]
    got = [(r["name"], r["status"]) for r in wire.find_manager_sessions(rows)]
    assert got == [("anything", "Running"), ("raymgr", "Pending")], got


def test_watch_sees_head_json_written_later() -> None:
    _no_cluster()
    assert wire._local_jobs_address() == ""
    _cluster()
    assert wire._local_jobs_address() == f"http://127.0.0.1:{HEAD_PORT}"


if __name__ == "__main__":
    head = ThreadingHTTPServer(("127.0.0.1", HEAD_PORT), FakeHead)
    head.daemon_threads = True
    threading.Thread(target=head.serve_forever, daemon=True).start()
    assert wire.start_relay() is not None
    tests = [(n, f) for n, f in globals().items() if n.startswith("test_") and callable(f)]
    for name, fn in tests:
        fn()
        print(f"ok {name}")
    print(f"{len(tests)} passed")
