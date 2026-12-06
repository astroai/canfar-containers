"""Best-effort: default OpenResearch compute to CANFAR batch (Ray under the hood).

Called from openresearch startup. Never fails the session.
- If a manager Jobs URL is already known (ASTROAI_RAY_JOBS_ADDRESS, which orx
  itself reads, or CANFAR_RAY_JOBS_ADDRESS), wire orx (``ray.json``).
- Else discover a Running/Pending ray-manager session via `canfar ps -o json`
  and derive the Jobs URL from its connect URL (or a persisted connect URL).
- Never set defaultBackend=ray without an address — orx would fall through to
  localhost:8265 and confuse first-run users.
- ``--watch`` keeps running and rewires orx when a cluster started later in
  the session persists a new connect URL or a headless manager writes
  ``head.json``.

Ray token: clusters run with ``RAY_AUTH_MODE=token`` and orx sends no token,
so ``--watch`` also runs a loopback relay (127.0.0.1:8266,
``ASTROAI_RAY_RELAY_PORT``) and orx is wired to it. The relay finds the live
head on every request (a headless head's pod IP from ``head.json``, else the
contributed manager's ``/dashboard``) and adds the token from
``~/.ray/auth_token``. Only processes in this session reach it, and they can
read the token file anyway.
"""

from __future__ import annotations

import contextlib
import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
from http.client import HTTPConnection, HTTPSConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import urlsplit

_LIB = Path(__file__).resolve().parent
if str(_LIB) not in sys.path:
    sys.path.insert(0, str(_LIB))
try:
    import ray_head  # noqa: E402
except ImportError:  # older image without ray_head.py: no headless discovery
    ray_head = None  # type: ignore[assignment]

RELAY_HOST = "127.0.0.1"


def _run(cmd: list[str], *, timeout: int) -> tuple[int, str, str]:
    try:
        proc = subprocess.run(
            cmd,
            capture_output=True,
            text=True,
            timeout=timeout,
            env=os.environ.copy(),
            check=False,
        )
        return proc.returncode, proc.stdout or "", proc.stderr or ""
    except FileNotFoundError:
        return 127, "", f"{cmd[0]} not found on PATH"
    except subprocess.TimeoutExpired:
        return 124, "", f"timed out after {timeout}s"
    except OSError as exc:
        return 1, "", str(exc)


def _parse_json_blob(text: str) -> Any | None:
    raw = (text or "").strip()
    if not raw:
        return None
    for marker in ("[", "{"):
        idx = raw.find(marker)
        if idx >= 0:
            raw = raw[idx:]
            break
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        return None


def _orx_config_dir() -> Path:
    xdg = os.environ.get("XDG_CONFIG_HOME", "").strip()
    if xdg:
        return Path(xdg) / "openresearch"
    return Path.home() / ".config" / "openresearch"


def canfar_sessions(*, timeout: int = 30) -> list[dict[str, Any]]:
    if shutil.which("canfar") is None:
        return []
    rc, out, _err = _run(["canfar", "ps", "-o", "json"], timeout=timeout)
    if rc != 0:
        return []
    data = _parse_json_blob(out)
    if isinstance(data, dict):
        return [data]
    if isinstance(data, list):
        return [r for r in data if isinstance(r, dict)]
    return []


def _session_status(row: dict[str, Any]) -> str:
    return str(row.get("status") or "")


def _session_image(row: dict[str, Any]) -> str:
    return str(row.get("image") or row.get("imageName") or "")


def _session_name(row: dict[str, Any]) -> str:
    return str(row.get("name") or "")


def _session_connect_url(row: dict[str, Any]) -> str:
    url = str(row.get("connectURL") or row.get("connectUrl") or "").strip()
    if url and not url.endswith("/"):
        url += "/"
    return url


_MANAGER_NAMES = frozenset({"raymgr", "orx-ray-stg", "ray-manager", "astroai-compute"})


def find_manager_sessions(sessions: list[dict[str, Any]] | None = None) -> list[dict[str, Any]]:
    """Running/Pending ray-manager sessions, as canfar-lab's ``find_manager``.

    A row that carries an image must run a ray-manager image: a Studio
    session that merely shares one of the names is not the manager. The names
    alone decide only for a row without an image.
    """
    rows = sessions if sessions is not None else canfar_sessions()
    out: list[dict[str, Any]] = []
    for row in rows:
        status = _session_status(row)
        if status not in {"Running", "Pending"}:
            continue
        image = _session_image(row).lower()
        name = _session_name(row).lower()
        if "ray-manager" in image or (not image and name in _MANAGER_NAMES):
            out.append(row)
    return out


def headless_jobs_address() -> str:
    """``http://<head pod IP>:<port>`` when a live headless manager wrote head.json."""
    if ray_head is None:
        return ""
    head, why = ray_head.resolve()
    return head.dashboard_url if head is not None and not why else ""


def relay_port() -> int:
    try:
        return int(os.environ.get("ASTROAI_RAY_RELAY_PORT") or 8266)
    except ValueError:
        return 8266


def relay_url() -> str:
    return f"http://{RELAY_HOST}:{relay_port()}"


def relay_running() -> bool:
    try:
        with socket.create_connection((RELAY_HOST, relay_port()), timeout=0.3):
            return True
    except OSError:
        return False


def orx_address(jobs_address: str) -> str:
    """What orx should call: the token relay when the cluster needs a token."""
    jobs = jobs_address.rstrip("/")
    if jobs.startswith(relay_url()):
        return jobs
    token = ray_head.read_token() if ray_head is not None else None
    if token and relay_running():
        return relay_url()
    return jobs


def jobs_url_from_connect(connect_url: str) -> str:
    base = connect_url.rstrip("/") + "/"
    # Dashboard reverse-proxy exposes Jobs API under /dashboard/
    return base + "dashboard"


def read_persisted_connect_url() -> str | None:
    clusters = Path.home() / ".canfar" / "lab" / "ray" / "clusters"
    if not clusters.is_dir():
        return None
    candidates: list[tuple[float, str]] = []
    for root in clusters.iterdir():
        if not root.is_dir():
            continue
        path = root / "connect-url"
        if not path.is_file():
            continue
        try:
            url = path.read_text(encoding="utf-8").strip()
            mtime = path.stat().st_mtime
        except OSError:
            continue
        if url:
            candidates.append((mtime, url if url.endswith("/") else url + "/"))
    if not candidates:
        return None
    candidates.sort(reverse=True)
    return candidates[0][1]


def _read_json(path: Path) -> dict[str, Any]:
    try:
        loaded = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return {}
    return loaded if isinstance(loaded, dict) else {}


def _write_json(path: Path, data: dict[str, Any]) -> None:
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    tmp.replace(path)


def wired_address() -> str:
    """The Ray Jobs address orx has saved (``ray.json``), or ""."""
    return str(_read_json(_orx_config_dir() / "ray.json").get("address") or "").rstrip("/")


def wire_orx(*, jobs_address: str, make_default: bool = True) -> dict[str, Any]:
    """Write OpenResearch Ray settings + optional default compute target.

    Merges into ``ray.json`` / ``settings.json`` (orx keeps fields it does not
    know). With ``make_default`` the default backend becomes ``ray``; without
    it, only an unset default is filled in, so a backend the user picked in
    Settings → Compute survives session restarts.
    """
    cfg = _orx_config_dir()
    cfg.mkdir(parents=True, exist_ok=True)
    jobs = jobs_address.rstrip("/")
    address = orx_address(jobs)
    ray_path = cfg / "ray.json"
    ray = _read_json(ray_path)
    ray["address"] = address
    _write_json(ray_path, ray)
    settings_path = cfg / "settings.json"
    settings = _read_json(settings_path)
    if make_default or not settings.get("defaultBackend"):
        if settings.get("defaultBackend") != "ray":
            settings.pop("defaultFlavor", None)
        settings["defaultBackend"] = "ray"
    _write_json(settings_path, settings)
    # In-process consumers (agent-wizard); orx itself reads ray.json first.
    if jobs != relay_url():
        os.environ["CANFAR_RAY_JOBS_ADDRESS"] = jobs
    os.environ["ASTROAI_RAY_JOBS_ADDRESS"] = address
    return {
        "ray_json": str(ray_path),
        "settings_json": str(settings_path),
        "address": address,
        "jobs_address": jobs,
        "default_backend": settings.get("defaultBackend"),
    }


def _env_jobs_address() -> str:
    for name in ("ASTROAI_RAY_JOBS_ADDRESS", "CANFAR_RAY_JOBS_ADDRESS"):
        value = (os.environ.get(name) or "").strip().rstrip("/")
        if value and not value.startswith(relay_url()):
            return value
    return ""


def discover_jobs_address() -> str:
    """Env, a live headless head (head.json), the persisted connect URL, then a
    Running manager in ``canfar ps``.

    Discovery only: never create a manager as a side effect of starting a
    session (the hub's Start batch compute and ``canfar lab cluster start``
    do that).
    """
    jobs = _env_jobs_address() or headless_jobs_address()
    if jobs:
        return jobs
    connect = read_persisted_connect_url()
    if not connect:
        managers = find_manager_sessions()
        running = [
            m for m in managers if _session_status(m) == "Running" and _session_connect_url(m)
        ]
        if running:
            connect = _session_connect_url(running[0])
    return jobs_url_from_connect(connect).rstrip("/") if connect else ""


def _local_jobs_address() -> str:
    """Cluster address from local files only (head.json, persisted connect URL)."""
    jobs = headless_jobs_address()
    if jobs:
        return jobs
    connect = read_persisted_connect_url()
    return jobs_url_from_connect(connect).rstrip("/") if connect else ""


def watch(interval: float) -> None:
    """Follow clusters started later in the session (``canfar lab cluster start``
    from an agent or a shell writes head.json or persists the manager connect
    URL; orx does not read them). Only local files are polled, never
    ``canfar ps``."""
    while True:
        time.sleep(interval)
        try:
            jobs = _local_jobs_address()
            if not jobs:
                continue
            if orx_address(jobs) != wired_address():
                wire_orx(jobs_address=jobs, make_default=False)
                sys.stderr.write(f"orx-wire-compute: Ray Jobs address -> {jobs}\n")
        except Exception as exc:  # noqa: BLE001 — best-effort, keep watching
            sys.stderr.write(f"orx-wire-compute: {exc}\n")


# ---------------------------------------------------------------------------
# Loopback relay: orx -> live head, with the Ray token
# ---------------------------------------------------------------------------

_START_ENV_JOBS = ""
_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "host",
    "content-length",
}
#: Caller credentials never go upstream; the relay sends its own.
_DROP = {"authorization", "x-ray-authorization", "cookie"}


def relay_upstream() -> tuple[str, dict[str, str]] | None:
    """``(base URL, auth headers)`` of the live cluster, or None."""
    token = ray_head.read_token() if ray_head is not None else None
    base = headless_jobs_address()
    if not base:
        connect = read_persisted_connect_url()
        base = jobs_url_from_connect(connect).rstrip("/") if connect else _START_ENV_JOBS
    if not base:
        return None
    headers: dict[str, str] = {}
    if token:
        headers["X-Ray-Authorization"] = f"Bearer {token}"
        headers["Authorization"] = f"Bearer {token}"
    canfar = os.environ.get("CANFAR_TOKEN", "").strip()
    if canfar and base.startswith("https://"):
        # The Skaha ingress reads Authorization; the manager reads X-Ray-Authorization.
        headers["Authorization"] = f"Bearer {canfar}"
    return base, headers


def _read_body(handler: BaseHTTPRequestHandler) -> bytes | None:
    if "chunked" in (handler.headers.get("Transfer-Encoding") or "").lower():
        out = b""
        while True:
            size = int(handler.rfile.readline().split(b";", 1)[0].strip() or b"0", 16)
            if size == 0:
                handler.rfile.readline()
                return out
            out += handler.rfile.read(size)
            handler.rfile.readline()
    length = int(handler.headers.get("Content-Length") or 0)
    return handler.rfile.read(length) if length > 0 else None


class RelayHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args: Any) -> None:
        pass

    def _fail(self, status: int, error: str) -> None:
        body = json.dumps({"error": error}).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        with contextlib.suppress(OSError):
            self.wfile.write(body)

    def _handle(self) -> None:
        try:
            body = _read_body(self)
        except (OSError, ValueError):
            self._fail(400, "bad request body")
            return
        target = relay_upstream()
        if target is None:
            self._fail(
                503,
                "No Ray cluster: start one with `canfar lab cluster start` or "
                "Start batch compute in the AstroAI hub.",
            )
            return
        base, auth = target
        parts = urlsplit(base)
        headers = {
            k: v for k, v in self.headers.items() if k.lower() not in _HOP | _DROP
        }
        headers.update(auth)
        headers["Host"] = parts.netloc
        conn_cls = HTTPSConnection if parts.scheme == "https" else HTTPConnection
        conn = conn_cls(parts.netloc, timeout=300)
        try:
            conn.request(self.command, parts.path.rstrip("/") + self.path, body=body, headers=headers)
            resp = conn.getresponse()
        except OSError as exc:
            conn.close()
            self._fail(502, f"Ray head {base} not reachable: {exc}")
            return
        self.send_response(resp.status, resp.reason)
        for key, value in resp.getheaders():
            if key.lower() in _HOP or key.lower() == "set-cookie":
                continue
            self.send_header(key, value)
        if resp.getheader("Content-Length") is not None:
            self.send_header("Content-Length", resp.getheader("Content-Length"))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        try:
            while self.command != "HEAD":
                chunk = resp.read1(1 << 16)
                if not chunk:
                    break
                self.wfile.write(chunk)
        except OSError:
            pass
        finally:
            conn.close()

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = _handle  # noqa: N815


def start_relay() -> ThreadingHTTPServer | None:
    """Serve the relay on 127.0.0.1 in a thread; None when the port is taken."""
    global _START_ENV_JOBS
    _START_ENV_JOBS = _env_jobs_address()
    try:
        server = ThreadingHTTPServer((RELAY_HOST, relay_port()), RelayHandler)
    except OSError as exc:
        sys.stderr.write(f"orx-wire-compute: relay not started ({exc})\n")
        return None
    server.daemon_threads = True
    threading.Thread(target=server.serve_forever, daemon=True, name="ray-relay").start()
    return server


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if "--watch" in args:
        start_relay()
    try:
        jobs = discover_jobs_address()
        if jobs:
            wire_orx(jobs_address=jobs, make_default=False)
    except Exception as exc:  # noqa: BLE001 — best-effort, never fail the session
        sys.stderr.write(f"orx-wire-compute: {exc}\n")
    if "--watch" in args:
        watch(float(os.environ.get("ASTROAI_ORX_WIRE_INTERVAL", "15")))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
