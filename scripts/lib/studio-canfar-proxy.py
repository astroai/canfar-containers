"""Public :5000 proxy for astroai/studio sessions on CANFAR.

Routes come from a tab table (``/opt/astroai/studio/tabs.json``, override with
``ASTROAI_TABS_FILE``). Each tab is ``{id, label, prefix, port}`` plus optional
keys; the ``/`` tab is dsh, everything else is matched by path prefix:

* ``strip``      (default true)  drop the tab prefix before forwarding and send
                                 ``X-Forwarded-Prefix``. Set false for tools that
                                 serve under their own base path (Jupyter, VS Code).
* ``bearer_env`` env var whose value is sent as ``Authorization: Bearer`` (Lab).
* ``badge``      path under the tab polled by the tab strip; a JSON
                 ``{"pending": n, "ready": bool, "kind": ...}`` puts a count on the tab.
* ``port_env``   env var that overrides ``port``.
* ``start``      (default false) start the tool the first time its tab is opened:
                 the proxy drops ``$ASTROAI_STUDIO_STATE/tools/<id>`` and
                 startup-studio.sh's supervisor starts (and keeps) it.
* ``align``      ``"end"`` puts the tab at the right end of the strip.
* ``layout``     ``"contain"``: fixed toolbars at top:0 go below the strip
                 (marimo); ``"viewport"``: shrink ``window.innerHeight`` for apps
                 that size from it (VS Code).
* ``patch``      ``"vscode"``: apply the image's VS Code machine settings as
                 embedder defaults, so workspace trust stays off (VS Code for
                 the Web keeps user settings in the browser).

Adding a tool later is one Dockerfile layer plus one line in tabs.json.

The proxy also: binds :5000 before the session is ready (Skaha liveness),
sends Connect to dsh's launch-token URL, rewrites dsh's absolute URLs under
``/session/contrib/<id>`` with a fetch/WebSocket/EventSource shim, splices
WebSockets, streams Server-Sent Events, injects the tab strip into HTML, and
answers ``/api/studio/status`` for the image healthcheck. Stdlib only.

``/ray/`` is the user's Ray dashboard (ray_head.py): the proxy reads
``~/.canfar/lab/ray/active`` and the cluster's ``head.json``, forwards HTTP and
WebSockets to the head pod's dashboard port and adds the Ray token there, so
the browser never holds it. Reads only, unless the caller itself sends the
token in a header. It is protected like every other Studio route: whoever can
open this session can use it (the Terminal tab gives as much).
"""

from __future__ import annotations

import contextlib
import html
import json
import os
import re
import select
import socket
import sys
from http.client import HTTPConnection
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlencode, urlparse, urlunparse

_LIB = Path(__file__).resolve().parent
if str(_LIB) not in sys.path:
    sys.path.insert(0, str(_LIB))
import ray_head  # noqa: E402
from canfar_owner_gate import OwnerGate, guard  # noqa: E402
from session_title import stick_html_title  # noqa: E402

PUBLIC_PORT = int(os.environ.get("ASTROAI_STUDIO_PORT", "5000"))
UPSTREAM_HOST = "127.0.0.1"
SESSION_ID = (os.environ.get("skaha_sessionid") or "").strip()  # noqa: SIM112
PREFIX = f"/session/contrib/{SESSION_ID}" if SESSION_ID else ""
TABS_FILE = os.environ.get("ASTROAI_TABS_FILE", "/opt/astroai/studio/tabs.json")
COOKIE_PREFIX = "dsh-auth-"
BRAND_TITLE = os.environ.get("ASTROAI_TAB_TITLE", "CANFAR Studio")
#: Square logo shown at the left of the tab strip (no text brand when present).
LOGO_FILE = os.environ.get("ASTROAI_TAB_LOGO", "/opt/astroai/studio/logo.png")
ASSET_ROUTE = "/__dsh/tabs.js"
LOGO_ROUTE = "/__dsh/logo.png"
STATUS_ROUTE = "/api/studio/status"
RAY_ROUTE = "/ray"

DEFAULT_TABS: list[dict[str, Any]] = [
    {"id": "agent", "label": "Chat", "prefix": "/", "port": 3080, "port_env": "DSH_PORT"},
    {
        "id": "lab",
        "label": "Settings",
        "icon": "gear",
        "align": "end",
        "prefix": "/lab",
        "port": 4792,
        "port_env": "CANFAR_LAB_WEB_PORT",
        "bearer_env": "CANFAR_LAB_WEB_TOKEN",
        "badge": "api/onboarding",
    },
]


# ---------------------------------------------------------------------------
# Tab table
# ---------------------------------------------------------------------------


#: Icons a tab may show instead of its label text (the label stays as the
#: accessible name and tooltip). Inline SVG paths, 24x24, currentColor.
ICONS = {
    "gear": (
        "M19.14 12.94c.04-.31.06-.62.06-.94s-.02-.63-.06-.94l2.03-1.58a.5.5 0 0 0 .12-.64"
        "l-1.92-3.32a.5.5 0 0 0-.61-.22l-2.39.96a7.03 7.03 0 0 0-1.62-.94l-.36-2.54A.5.5 0 0 0"
        " 13.9 2h-3.84a.5.5 0 0 0-.49.42l-.36 2.54c-.59.24-1.13.56-1.62.94l-2.39-.96a.5.5 0 0 0"
        "-.61.22L2.67 8.48a.5.5 0 0 0 .12.64l2.03 1.58c-.04.31-.06.63-.06.94s.02.63.06.94"
        "l-2.03 1.58a.5.5 0 0 0-.12.64l1.92 3.32c.13.22.39.3.61.22l2.39-.96c.5.38 1.03.7 1.62"
        ".94l.36 2.54c.05.24.25.42.49.42h3.84c.24 0 .44-.18.49-.42l.36-2.54c.59-.24 1.13-.56"
        " 1.62-.94l2.39.96c.22.08.48 0 .61-.22l1.92-3.32a.5.5 0 0 0-.12-.64l-2.03-1.58Z"
        "M12 15.6a3.6 3.6 0 1 1 0-7.2 3.6 3.6 0 0 1 0 7.2Z"
    ),
}


def _clean_tab(raw: Any) -> dict[str, Any] | None:
    if not isinstance(raw, dict):
        return None
    prefix = str(raw.get("prefix") or "").rstrip("/") or "/"
    if not re.fullmatch(r"/[A-Za-z0-9_.-]*", prefix):
        return None
    try:
        port = int(raw.get("port_env") and os.environ.get(raw["port_env"]) or raw["port"])
    except (KeyError, TypeError, ValueError):
        return None
    tab_id = str(raw.get("id") or prefix.strip("/") or "root")
    return {
        "id": tab_id,
        "label": str(raw.get("label") or tab_id),
        "prefix": prefix,
        "port": port,
        "strip": bool(raw.get("strip", True)),
        "bearer_env": str(raw.get("bearer_env") or ""),
        "badge": str(raw.get("badge") or "").lstrip("/"),
        "start": bool(raw.get("start")),
        "align": "end" if raw.get("align") == "end" else "",
        "patch": str(raw.get("patch") or ""),
        "layout": str(raw.get("layout") or ""),
        "icon": raw["icon"] if isinstance(raw.get("icon"), str) and raw["icon"] in ICONS else "",
    }


def load_tabs(path: str = TABS_FILE) -> list[dict[str, Any]]:
    """Tabs in display order. Falls back to Chat + Settings when the file is unusable."""
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        rows = data.get("tabs") if isinstance(data, dict) else data
    except (OSError, ValueError):
        rows = None
    tabs = [t for t in (_clean_tab(r) for r in rows or []) if t]
    if not any(t["prefix"] == "/" for t in tabs):
        tabs = [t for t in (_clean_tab(r) for r in DEFAULT_TABS) if t]
    return tabs


TABS = load_tabs()


def match_tab(route: str, tabs: list[dict[str, Any]] | None = None) -> dict[str, Any]:
    """Longest prefix wins; the ``/`` tab (dsh) catches everything else."""
    tabs = TABS if tabs is None else tabs
    best = next(t for t in tabs if t["prefix"] == "/")
    for tab in tabs:
        p = tab["prefix"]
        if p != "/" and (route == p or route.startswith(p + "/")) and len(p) > len(best["prefix"]):
            best = tab
    return best


def request_start(tab: dict[str, Any]) -> bool:
    """Ask startup-studio.sh to start *tab*'s tool; False when there is no supervisor."""
    state = os.environ.get("ASTROAI_STUDIO_STATE", "").strip()
    if not state or not tab["start"] or not re.fullmatch(r"[a-z0-9-]+", tab["id"]):
        return False
    try:
        tools = Path(state) / "tools"
        tools.mkdir(parents=True, exist_ok=True)
        (tools / tab["id"]).touch()
    except OSError:
        return False
    return True


def _tool_marker(tab: dict[str, Any], kind: str) -> Path | None:
    state = os.environ.get("ASTROAI_STUDIO_STATE", "").strip()
    if not state or not re.fullmatch(r"[a-z0-9-]+", tab["id"]):
        return None
    return Path(state) / "tool-state" / f"{tab['id']}.{kind}"


def tool_failed_log(tab: dict[str, Any]) -> str | None:
    """The log path when startup-studio.sh gave up starting *tab*'s tool."""
    marker = _tool_marker(tab, "failed")
    try:
        return marker.read_text(encoding="utf-8").strip() or "(no log)" if marker else None
    except OSError:
        return None


def clear_tool_failure(tab: dict[str, Any]) -> None:
    marker = _tool_marker(tab, "failed")
    if marker:
        with contextlib.suppress(OSError):
            marker.unlink()


def tool_ran_before(tab: dict[str, Any]) -> bool:
    marker = _tool_marker(tab, "started")
    return bool(marker and marker.exists())


def tab_href(tab: dict[str, Any]) -> str:
    return f"{PREFIX}/" if tab["prefix"] == "/" else f"{PREFIX}{tab['prefix']}/"


# ---------------------------------------------------------------------------
# dsh launch token (Connect)
# ---------------------------------------------------------------------------


def read_launch_token() -> str | None:
    """dsh's launch token, captured from its boot log by startup-studio.sh."""
    path = os.environ.get("ASTROAI_DSH_TOKEN_FILE", "").strip()
    if not path:
        return None
    try:
        return Path(path).read_text(encoding="utf-8").strip() or None
    except OSError:
        return None


def has_dsh_auth_cookie(cookie_header: str | None) -> bool:
    return any(p.strip().startswith(COOKIE_PREFIX) for p in (cookie_header or "").split(";"))


def expire_dsh_auth_cookies(cookie_header: str | None) -> list[str]:
    out: list[str] = []
    seen: set[str] = set()
    for part in (cookie_header or "").split(";"):
        name = part.strip().split("=", 1)[0].strip()
        if name.startswith(COOKIE_PREFIX) and name not in seen:
            seen.add(name)
            out.append(f"{name}=; Max-Age=0; Path=/")
            if PREFIX:
                out.append(f"{name}=; Max-Age=0; Path={PREFIX}/")
    return out


ONBOARDED_COOKIE = "astroai-onboarded"


def onboarding_redirect(handler: BaseHTTPRequestHandler) -> tuple[str | None, bool]:
    """First Agent page a browser loads in a brand-new session: go to the checklist.

    Returns (location, remember). Asks the badge tab (the Lab) once; *remember*
    means set a cookie so later loads skip the check. When the Lab is not up
    yet, neither: the next load asks again and the badge still shows.
    """
    cookies = handler.headers.get("Cookie") or ""
    if any(p.strip().startswith(ONBOARDED_COOKIE + "=") for p in cookies.split(";")):
        return None, False
    tab = next((t for t in TABS if t["badge"] and t["prefix"] != "/"), None)
    if tab is None:
        return None, False
    headers = {"Accept": "application/json"}
    token = os.environ.get(tab["bearer_env"], "").strip() if tab["bearer_env"] else ""
    if token:
        headers["Authorization"] = f"Bearer {token}"
    path = f"/{tab['badge']}" if tab["strip"] else f"{PREFIX}{tab['prefix']}/{tab['badge']}"
    conn = HTTPConnection(UPSTREAM_HOST, tab["port"], timeout=4)
    try:
        conn.request("GET", path, headers=headers)
        resp = conn.getresponse()
        data = json.loads(resp.read()) if resp.status == 200 else None
    except (OSError, ValueError):
        return None, False
    finally:
        conn.close()
    if not isinstance(data, dict):
        return None, False
    if data.get("kind") == "new" and not data.get("ready"):
        return tab_href(tab), True
    return None, True


def onboarded_cookie() -> str:
    return f"{ONBOARDED_COOKIE}=1; Path={PREFIX or ''}/; Max-Age=2592000; SameSite=Lax"


def is_index_path(path: str) -> bool:
    route = urlparse(path).path or "/"
    return route in ("/", "") or bool(PREFIX and route in (PREFIX, f"{PREFIX}/"))


def index_token_redirect(path: str, cookie_header: str | None) -> str | None:
    """Connect lands on ``/`` with no token: send it to dsh's launch-token URL."""
    if not is_index_path(path):
        return None
    query = parse_qs(urlparse(path).query, keep_blank_values=True)
    if query.get("token") or has_dsh_auth_cookie(cookie_header):
        return None
    token = read_launch_token()
    if not token:
        return None
    query["token"] = [token]
    return urlunparse(("", "", f"{PREFIX}/", "", urlencode(query, doseq=True), ""))


def rewrite_set_cookie(value: str) -> str:
    """dsh's Strict cookies would be dropped after the portal → workloads hop.

    ``Path=/`` is shared by every session on the workloads host, so a second
    open session would overwrite this one's login: scope it to the session.
    """
    value = re.sub(r"(?i)SameSite=Strict", "SameSite=Lax", value)
    if PREFIX:
        value = re.sub(r"(?i)(;\s*Path=)/(?=\s*(;|$))", rf"\g<1>{PREFIX}/", value)
    return value


def rewrite_location(value: str) -> str:
    if not PREFIX or not value.startswith("/") or value.startswith("//"):
        return value
    if value == PREFIX or value.startswith((PREFIX + "/", PREFIX + "?")):
        return value
    return PREFIX + value


# ---------------------------------------------------------------------------
# dsh body rewrite (absolute URLs under the Skaha session path)
# ---------------------------------------------------------------------------

REWRITE_TYPES = (
    "text/html",
    "text/css",
    "text/javascript",
    "application/javascript",
    "application/x-javascript",
)  # never JSON: dsh returns file contents and transcripts as JSON
DSH_ABS_PREFIXES = ("/api/", "/assets/", "/favicon", "/plugins/", "/open-in-app/")

# Keep dsh's channel string "/api"; only network URLs get the session prefix.
API_SHIM = """<script data-astroai-api-shim>
(function () {
  var P = {prefix};
  if (!P) return;
  var T = globalThis.__DSH_TRANSPORT__ || (globalThis.__DSH_TRANSPORT__ = {});
  T.ownsHost = true;
  function needs(p) {
    return (p === "/api" || p.indexOf("/api/") === 0 || p.indexOf("/plugins/") === 0 ||
            p.indexOf("/open-in-app/") === 0) && p.indexOf(P + "/") !== 0;
  }
  function rewrite(u) {
    try {
      var url = new URL(u, location.href);
      if (url.origin === location.origin && needs(url.pathname)) {
        url.pathname = P + url.pathname;
        return url.href;
      }
    } catch (e) {}
    return u;
  }
  var F = window.fetch;
  window.fetch = function (input, init) {
    if (typeof input === "string") input = rewrite(input);
    else if (input instanceof URL) input = new URL(rewrite(input.href));
    else if (typeof Request !== "undefined" && input instanceof Request)
      input = new Request(rewrite(input.url), input);
    return F.call(this, input, init);
  };
  function wrap(C) {
    function W(url, arg) {
      return arg === undefined ? new C(rewrite(url)) : new C(rewrite(url), arg);
    }
    W.prototype = C.prototype;
    ["CONNECTING", "OPEN", "CLOSING", "CLOSED"].forEach(function (k) {
      if (k in C) W[k] = C[k];
    });
    return W;
  }
  window.WebSocket = wrap(window.WebSocket);
  if (typeof window.EventSource === "function") window.EventSource = wrap(window.EventSource);
})();
</script>"""


def _after_head(text: str, snippet: str) -> str:
    head = text.lower().find("<head")
    gt = text.find(">", head) if head >= 0 else -1
    return text[: gt + 1] + snippet + text[gt + 1 :] if gt >= 0 else snippet + text


def rewrite_dsh_body(data: bytes, content_type: str) -> bytes:
    ctype = content_type.split(";", 1)[0].strip().lower()
    if ctype not in REWRITE_TYPES:
        return data
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return data
    if PREFIX:
        for p in DSH_ABS_PREFIXES:
            for q in ('"', "'", "`"):
                text = text.replace(f"{q}{PREFIX}{p}", f"{q}__KEEP__{p}")
                text = text.replace(f"{q}{p}", f"{q}{PREFIX}{p}")
                text = text.replace(f"{q}__KEEP__{p}", f"{q}{PREFIX}{p}")
    if ctype == "text/html":
        if PREFIX:
            for q in ('"', "'"):
                text = text.replace(f"<base href={q}/{q}", f"<base href={q}{PREFIX}/{q}")
            if "data-astroai-api-shim" not in text:
                text = _after_head(text, API_SHIM.replace("{prefix}", json.dumps(PREFIX)))
        text = stick_html_title(text, BRAND_TITLE)
    return text.encode("utf-8")


# ---------------------------------------------------------------------------
# Tab strip
# ---------------------------------------------------------------------------

TAB_HEIGHT = 30

# Shadow root keeps host CSS out; same-origin script so page CSPs that block
# inline script still run it. The page is pushed down by TAB_HEIGHT.
TABS_JS = r"""(function () {
  if (window.__astroaiTabs) return;
  window.__astroaiTabs = true;
  var el = document.getElementById("astroai-tabs-config");
  if (!el) return;
  var cfg;
  try { cfg = JSON.parse(el.textContent); } catch (e) { return; }
  var H = cfg.height;
  var host = document.createElement("div");
  host.setAttribute("data-astroai-tabs", "");
  host.style.cssText = "position:fixed;top:0;left:0;right:0;height:" + H + "px;z-index:2147483646;";
  var root = host.attachShadow({ mode: "open" });
  root.innerHTML =
    "<style>" +
    ":host{all:initial}" +
    "nav{box-sizing:border-box;height:" + H + "px;display:flex;align-items:stretch;gap:2px;" +
    "padding:0 8px;font:500 13px/1 system-ui,-apple-system,'Segoe UI',sans-serif;" +
    "background:#0f1222;color:#a6accd;border-bottom:1px solid #262a40;" +
    "overflow-x:auto;scrollbar-width:none}" +
    ".brand{display:flex;align-items:center;padding:0 10px 0 2px;color:#e4e6f5;font-weight:650}" +
    ".brand img{width:20px;height:20px;border-radius:5px;display:block}" +
    "a.icon{padding:0 10px}a.icon svg{width:18px;height:18px;fill:currentColor;display:block}" +
    "a{display:flex;align-items:center;gap:6px;padding:0 12px;color:inherit;text-decoration:none;" +
    "border-bottom:2px solid transparent;white-space:nowrap;flex:none}" +
    "@media (max-width:540px){.brand{display:none}a{padding:0 9px}}" +
    "a:hover{color:#e4e6f5;background:#1a1e33}" +
    "a:focus-visible{outline:2px solid #7aa2f7;outline-offset:-2px}" +
    "a[aria-current=page]{color:#fff;border-bottom-color:#7aa2f7}" +
    ".b{min-width:16px;height:16px;padding:0 4px;box-sizing:border-box;border-radius:8px;" +
    "background:#e0af68;color:#1a1b26;font-size:11px;font-weight:700;display:none;" +
    "align-items:center;justify-content:center}" +
    ".b.on{display:inline-flex}" +
    "@media (prefers-color-scheme: light){" +
    "nav{background:#f4f5fa;color:#4c5068;" +
    "border-bottom-color:#d8dbe8}.brand{color:#1c1e2b}a:hover{background:#e6e8f2;color:#1c1e2b}" +
    "a[aria-current=page]{color:#1c1e2b;border-bottom-color:#3d59a1}}" +
    "</style><nav aria-label='Session'></nav>";
  var nav = root.querySelector("nav");
  var brand = document.createElement("span");
  brand.className = "brand";
  if (cfg.logo) {
    var img = document.createElement("img");
    img.src = cfg.logo;
    img.alt = cfg.brand;
    img.title = cfg.brand;
    img.onerror = function () { brand.textContent = cfg.brand; };
    brand.appendChild(img);
  } else {
    brand.textContent = cfg.brand;
  }
  nav.appendChild(brand);
  var badges = {}, spaced = false;
  cfg.tabs.forEach(function (t) {
    if (t.end && !spaced) {
      var gap = document.createElement("span");
      gap.style.flex = "1 1 auto";
      nav.appendChild(gap);
      spaced = true;
    }
    var a = document.createElement("a");
    a.href = t.href;
    if (t.icon) {
      a.className = "icon";
      a.title = t.label;
      a.setAttribute("aria-label", t.label);
      var svg = document.createElementNS("http://www.w3.org/2000/svg", "svg");
      svg.setAttribute("viewBox", "0 0 24 24");
      svg.setAttribute("aria-hidden", "true");
      var path = document.createElementNS("http://www.w3.org/2000/svg", "path");
      path.setAttribute("d", t.icon);
      svg.appendChild(path);
      a.appendChild(svg);
    } else {
      a.textContent = t.label;
    }
    if (t.id === cfg.active) a.setAttribute("aria-current", "page");
    if (t.badge) {
      var b = document.createElement("span");
      b.className = "b";
      a.appendChild(b);
      badges[t.id] = { el: b, a: a, url: t.href + t.badge, tab: t };
    }
    nav.appendChild(a);
  });
  var style = document.createElement("style");
  style.setAttribute("data-astroai-tabs-style", "");
  style.textContent =
    "html{scroll-padding-top:" + H + "px}" +
    "body{margin-top:" + H + "px!important;height:calc(100% - " + H + "px)!important}" +
    "body>#root,body>#app,body>main{height:calc(100dvh - " + H + "px)!important;" +
    "min-height:0!important;max-height:calc(100dvh - " + H + "px)!important}" +
    // JupyterLab pins its shell to the viewport; move it below the strip.
    "body>#main.jp-LabShell{top:" + H + "px!important}" +
    // "contain": the body becomes the containing block of fixed elements, so an
    // app's top:0 toolbars land below the strip (the strip then lives outside body).
    (cfg.layout === "contain" ? "body{transform:translateZ(0)}" : "");
  (document.head || document.documentElement).appendChild(style);
  // "viewport": the app sizes itself from window.innerHeight (VS Code); report
  // the height below the strip so its status bar stays on screen.
  var ih = Object.getOwnPropertyDescriptor(window, "innerHeight");
  if (cfg.layout === "viewport" && ih && ih.get && ih.configurable) {
    Object.defineProperty(window, "innerHeight", {
      configurable: true,
      get: function () { return Math.max(0, ih.get.call(window) - H); },
    });
  }
  function mount() {
    if (cfg.layout === "contain") document.documentElement.appendChild(host);
    else document.body.insertBefore(host, document.body.firstChild);
  }
  if (document.body) mount(); else document.addEventListener("DOMContentLoaded", mount);

  Object.keys(badges).forEach(function (id) {
    var s = badges[id];
    var timer = null;
    function poll() {
      fetch(s.url, { credentials: "same-origin", headers: { Accept: "application/json" } })
        .then(function (r) { return r.ok ? r.json() : null; })
        .then(function (d) {
          var n = d && !d.ready ? Number(d.pending) || 0 : 0;
          s.el.textContent = n ? String(n) : "";
          s.el.classList.toggle("on", n > 0);
          s.a.title = n ? s.tab.label + ": " + n + " step" + (n === 1 ? "" : "s") +
            " left to set up this session" : s.tab.label;
          timer = setTimeout(poll, n ? 5000 : 60000);
        })
        .catch(function () { timer = setTimeout(poll, 15000); });
    }
    poll();
    document.addEventListener("visibilitychange", function () {
      if (document.visibilityState === "visible") { clearTimeout(timer); poll(); }
    });
  });

  // Session tabs (canfar lab save/resume): remember which tabs this session
  // opened and the file each shows, post them to Settings, and after a resume
  // reopen the saved active tab once. Best effort: Settings may be down.
  var lab = cfg.tabs.filter(function (t) { return t.id === "lab"; })[0];
  if (!lab) return;
  var api = lab.href + "api/session/tabs";
  var hrefOf = {};
  cfg.tabs.forEach(function (t) { hrefOf[t.id] = t.href; });
  var KEY = "astroai-tabs:" + lab.href, DONE = "astroai-tabs-resumed:" + lab.href;
  function store(k, v) {
    try { if (v === undefined) return localStorage.getItem(k); localStorage.setItem(k, v); }
    catch (e) { return null; }
  }
  function currentFile() {
    var p = decodeURIComponent(location.pathname), q = new URLSearchParams(location.search);
    if (cfg.active === "jupyter") {
      var m = p.match(/\/lab\/(?:workspaces\/[^/]+\/)?tree\/(.+)$/);
      return m ? m[1] : "";
    }
    if (cfg.active === "marimo") return q.get("file") || "";
    if (cfg.active === "vscode") return q.get("folder") || q.get("workspace") || "";
    return "";
  }
  function fileHref(id, file) {
    var h = hrefOf[id];
    if (!h || !file) return h;
    if (id === "jupyter") return h + "lab/tree/" + file.split("/").map(encodeURIComponent).join("/");
    if (id === "marimo") return h + "?file=" + encodeURIComponent(file);
    if (id === "vscode") return h + "?folder=" + encodeURIComponent(file);
    return h;
  }
  var state;
  try { state = JSON.parse(store(KEY) || "{}"); } catch (e) { state = {}; }
  state.tabs = state.tabs || {};
  var postTimer = null;
  function post() {
    clearTimeout(postTimer);
    postTimer = setTimeout(function () {
      var tabs = Object.keys(state.tabs).filter(function (id) { return hrefOf[id]; })
        .map(function (id) { return { id: id, files: state.tabs[id].slice(-200) }; });
      if (!tabs.length) return;
      fetch(api, {
        method: "POST", credentials: "same-origin",
        headers: { "Content-Type": "application/json", "X-Canfar-Lab": "1" },
        body: JSON.stringify({ tabs: tabs, active: hrefOf[state.active] ? state.active : tabs[0].id }),
      }).catch(function () {});
    }, 1500);
  }
  function record() {
    var files = state.tabs[cfg.active] || (state.tabs[cfg.active] = []);
    var f = currentFile();
    if (f) {
      var i = files.indexOf(f);
      if (i >= 0) files.splice(i, 1);
      files.push(f);
    }
    state.active = cfg.active;
    store(KEY, JSON.stringify(state));
    post();
  }
  function track() {
    record();
    // SPAs (JupyterLab, marimo) change the open file without a page load.
    var last = location.href;
    setInterval(function () {
      if (location.href !== last) { last = location.href; record(); }
    }, 3000);
  }
  if (store(DONE)) { track(); return; }
  fetch(api, { credentials: "same-origin", headers: { Accept: "application/json" } })
    .then(function (r) { return r.ok ? r.json() : null; })
    .then(function (d) {
      if (!d || String(d.source || "").indexOf("snapshot:") !== 0) { track(); return; }
      store(DONE, "1");
      var saved = {};
      (d.tabs || []).forEach(function (t) { if (hrefOf[t.id]) saved[t.id] = (t.files || []).slice(); });
      state = { tabs: saved, active: hrefOf[d.active] ? d.active : cfg.active };
      store(KEY, JSON.stringify(state));
      var files = saved[state.active] || [];
      var target = fileHref(state.active, files[files.length - 1]);
      if (state.active !== cfg.active && target) { location.assign(target); return; }
      track();
    })
    .catch(function () { track(); });
})();
"""


def tabs_snippet(active: str) -> str:
    cfg = {
        "brand": BRAND_TITLE,
        "logo": f"{PREFIX}{LOGO_ROUTE}" if Path(LOGO_FILE).is_file() else "",
        "height": TAB_HEIGHT,
        "active": active,
        "layout": next((t["layout"] for t in TABS if t["id"] == active), ""),
        "tabs": [
            {
                "id": t["id"],
                "label": t["label"],
                "href": tab_href(t),
                "badge": t["badge"],
                "end": t["align"] == "end",
                "icon": ICONS.get(t["icon"], ""),
            }
            for t in TABS
        ],
    }
    payload = json.dumps(cfg).replace("</", "<\\/")
    return (
        f'<script id="astroai-tabs-config" type="application/json">{payload}</script>'
        f'<script src="{PREFIX}{ASSET_ROUTE}" defer></script>'
    )


VSCODE_SETTINGS = os.environ.get(
    "ASTROAI_VSCODE_SETTINGS", "/opt/openvscode-server/data/Machine/settings.json"
)
_VSCODE_CONFIG_RE = re.compile(
    r'(<meta id="vscode-workbench-web-configuration" data-settings=")([^"]*)(")'
)


def patch_vscode(data: bytes, content_type: str) -> bytes:
    """Machine settings as ``configurationDefaults``; workspace trust off."""
    if content_type.split(";", 1)[0].strip().lower() != "text/html":
        return data
    try:
        text = data.decode("utf-8")
        defaults = json.loads(Path(VSCODE_SETTINGS).read_text(encoding="utf-8"))
    except (UnicodeDecodeError, OSError, ValueError):
        return data
    if not isinstance(defaults, dict):
        return data

    def patch(m: re.Match[str]) -> str:
        try:
            cfg = json.loads(html.unescape(m.group(2)))
        except ValueError:
            return m.group(0)
        cfg["configurationDefaults"] = {**cfg.get("configurationDefaults", {}), **defaults}
        if defaults.get("security.workspace.trust.enabled") is False:
            cfg["enableWorkspaceTrust"] = False
        return m.group(1) + html.escape(json.dumps(cfg), quote=True) + m.group(3)

    return _VSCODE_CONFIG_RE.sub(patch, text, count=1).encode("utf-8")


def inject_tabs(data: bytes, content_type: str, active: str) -> bytes:
    if content_type.split(";", 1)[0].strip().lower() != "text/html":
        return data
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        return data
    if "astroai-tabs-config" in text:
        return data
    snippet = tabs_snippet(active)
    idx = text.lower().rfind("</body>")
    text = text[:idx] + snippet + text[idx:] if idx >= 0 else text + snippet
    return text.encode("utf-8")


# ---------------------------------------------------------------------------
# Forwarding
# ---------------------------------------------------------------------------

HOP_BY_HOP = {
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailers",
    "transfer-encoding",
    "upgrade",
    "content-length",
}

STARTING_HTML = (
    b"<!DOCTYPE html><html><head><meta charset='utf-8'/>"
    b"<meta name='viewport' content='width=device-width,initial-scale=1'/>"
    b"<meta http-equiv='refresh' content='3'/><title>CANFAR Studio</title></head>"
    b"<body style='margin:0;font:15px/1.5 system-ui,sans-serif;"
    b"background:#0f1222;color:#e4e6f5'>"
    b"<div style='max-width:520px;margin:18vh auto 0;padding:0 16px'>"
    b"<h1 style='font-size:20px;margin:0 0 8px'>Your session is starting</h1>"
    b"<p style='color:#a6accd;margin:0'>Usually under a minute; this page refreshes by itself. "
    b"Still here after 5 minutes? Check the session's logs on the CANFAR portal.</p>"
    b"</div></body></html>"
)


def unavailable_html(label: str, *, first_start: bool = False) -> bytes:
    note = (
        "First start in this session: a few seconds."
        if first_start
        else "It is starting or restarting."
    )
    label = html.escape(label)
    return (
        "<!DOCTYPE html><html><head><meta charset='utf-8'/>"
        "<meta name='viewport' content='width=device-width,initial-scale=1'/>"
        f"<meta http-equiv='refresh' content='2'/><title>{label}</title></head>"
        "<body style='margin:0;font:15px/1.5 system-ui,sans-serif;"
        "background:#0f1222;color:#e4e6f5'>"
        "<div style='max-width:520px;margin:18vh auto 0;padding:0 16px'>"
        f"<h1 style='font-size:20px;margin:0 0 8px'>Opening {label}…</h1>"
        f"<p style='color:#a6accd;margin:0'>{note} This page refreshes by itself.</p>"
        "</div></body></html>"
    ).encode()


def failed_html(label: str, log: str, retry_href: str) -> bytes:
    """No auto-refresh: the tool gave up, so say so and offer one retry."""
    return (
        "<!DOCTYPE html><html><head><meta charset='utf-8'/>"
        "<meta name='viewport' content='width=device-width,initial-scale=1'/>"
        f"<title>{html.escape(label)}</title></head>"
        "<body style='margin:0;font:15px/1.5 system-ui,sans-serif;"
        "background:#0f1222;color:#e4e6f5'>"
        "<div style='max-width:560px;margin:18vh auto 0;padding:0 16px'>"
        f"<h1 style='font-size:20px;margin:0 0 8px'>{html.escape(label)} could not start</h1>"
        "<p style='color:#a6accd;margin:0 0 16px'>It exited right after starting, several "
        "times. To see why, run this in the Terminal tab:<br/>"
        f"<code style='color:#e4e6f5'>tail -50 {html.escape(log)}</code></p>"
        f"<a href='{html.escape(retry_href)}' style='display:inline-block;padding:8px 14px;"
        "border-radius:8px;background:#4f46e5;color:#fff;text-decoration:none'>Try again</a>"
        "</div></body></html>"
    ).encode()


def _send(handler: BaseHTTPRequestHandler, status: int, body: bytes, ctype: str) -> None:
    handler.send_response(status)
    handler.send_header("Content-Type", ctype)
    handler.send_header("Cache-Control", "no-store")
    handler.send_header("Content-Length", str(len(body)))
    handler.send_header("Connection", "close")  # any request body is left unread
    handler.end_headers()
    handler.close_connection = True
    if handler.command != "HEAD":
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            handler.wfile.write(body)


def _redirect(
    handler: BaseHTTPRequestHandler, location: str, cookies: tuple[str, ...] | list[str] = ()
) -> None:
    handler.send_response(302, "Found")
    handler.send_header("Location", location)
    handler.send_header("Cache-Control", "no-store")
    for cookie in cookies:
        handler.send_header("Set-Cookie", cookie)
    handler.send_header("Content-Length", "0")
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.close_connection = True


def port_open(port: int) -> bool:
    try:
        with socket.create_connection((UPSTREAM_HOST, port), timeout=0.2):
            return True
    except OSError:
        return False


def studio_status() -> dict[str, Any]:
    services = {
        t["id"]: {"name": t["label"], "port": t["port"], "up": port_open(t["port"])} for t in TABS
    }
    return {
        "status": "ready" if any(s["up"] for s in services.values()) else "starting",
        "image": "studio",
        "session_id": SESSION_ID or None,
        "prefix": PREFIX or None,
        "services": services,
    }


def tab_location(tab: dict[str, Any], value: str) -> str:
    """Absolute redirects from a stripped tab go back under that tab's prefix."""
    if tab["prefix"] == "/" or not tab["strip"]:
        return rewrite_location(value)
    if value.startswith("/") and not value.startswith("//"):
        return f"{PREFIX}{tab['prefix']}{value}"
    return value


def upstream_path(path: str) -> str:
    """Strip Skaha's ``/session/contrib/<id>``, also when it appears twice.

    dsh joins some paths onto ``document.baseURI`` (``new URL("/api/remote.mux"
    .slice(1), baseURI)``); after the body rewrite that string already carries
    the prefix, so the browser asks for ``<prefix><prefix>/api/...``.
    """
    if not PREFIX:
        return path
    parsed = urlparse(path)
    route = parsed.path or "/"
    if not (route == PREFIX or route.startswith(PREFIX + "/")):
        return path
    while route == PREFIX or route.startswith(PREFIX + "/"):
        route = route[len(PREFIX) :] or "/"
    return urlunparse(("", "", route, "", parsed.query, ""))


def _upstream_headers(handler: BaseHTTPRequestHandler, tab: dict[str, Any]) -> dict[str, str]:
    headers = {
        k: v
        for k, v in handler.headers.items()
        if k.lower() not in HOP_BY_HOP
        and k.lower() not in ("host", "accept-encoding", "x-forwarded-prefix")
    }
    host = handler.headers.get("Host") or handler.headers.get("X-Forwarded-Host")
    if host:
        headers["Host"] = host.split(",", 1)[0].strip()
    headers["Accept-Encoding"] = "identity"
    if tab["prefix"] != "/" and tab["strip"]:
        headers["X-Forwarded-Prefix"] = f"{PREFIX}{tab['prefix']}"
    if tab["bearer_env"]:
        for k in [k for k in headers if k.lower() == "authorization"]:
            del headers[k]
        token = os.environ.get(tab["bearer_env"], "").strip()
        if token:
            headers["Authorization"] = f"Bearer {token}"
    return headers


def _splice(client: socket.socket, upstream: socket.socket) -> None:
    pair = [client, upstream]
    with contextlib.suppress(OSError):
        while True:
            readable, _, _ = select.select(pair, [], [], 300)
            for src in readable:
                data = src.recv(65536)
                if not data:
                    return
                (upstream if src is client else client).sendall(data)


def forward_websocket(
    handler: BaseHTTPRequestHandler,
    port: int,
    path: str,
    headers: dict[str, str],
    host: str = UPSTREAM_HOST,
) -> None:
    try:
        upstream = socket.create_connection((host, port), timeout=30)
    except OSError as exc:
        handler.send_error(502, f"upstream unreachable: {exc}")
        return
    lines = [f"{handler.command} {path} HTTP/1.1"]
    lines += [f"{k}: {v}" for k, v in headers.items()]
    lines += ["Connection: Upgrade", f"Upgrade: {handler.headers.get('Upgrade', 'websocket')}"]
    try:
        upstream.sendall(("\r\n".join(lines) + "\r\n\r\n").encode("iso-8859-1"))
        upstream.settimeout(None)
        _splice(handler.connection, upstream)
    except OSError:
        pass
    finally:
        with contextlib.suppress(OSError):
            upstream.close()
        handler.close_connection = True


def wants_tabs(handler: BaseHTTPRequestHandler, tab_route: str) -> bool:
    """Only top-level pages get the strip, never iframes or previewed user files.

    Browsers send ``Sec-Fetch-Dest`` to secure origins only; without it, a
    request that asks for HTML first is a page view.
    """
    dest = handler.headers.get("Sec-Fetch-Dest")
    if dest:
        return dest == "document"
    return (handler.headers.get("Accept") or "").lstrip().startswith("text/html") or tab_route in (
        "",
        "/",
    )


def forward(
    handler: BaseHTTPRequestHandler,
    tab: dict[str, Any],
    path: str,
    *,
    tab_route: str = "/",
    set_cookies: list[str] | None = None,
) -> None:
    headers = _upstream_headers(handler, tab)
    conn_hdr = handler.headers.get("Connection", "").lower()
    if "upgrade" in conn_hdr and handler.headers.get("Upgrade", "").lower() == "websocket":
        forward_websocket(handler, tab["port"], path, headers)
        return

    if "chunked" in handler.headers.get("Transfer-Encoding", "").lower():
        _send(handler, 411, b"Send a Content-Length.", "text/plain; charset=utf-8")
        return
    try:
        length = int(handler.headers.get("Content-Length", "0") or "0")
    except ValueError:
        length = -1
    if length < 0:
        _send(handler, 400, b"Bad Content-Length.", "text/plain; charset=utf-8")
        return
    body = handler.rfile.read(length) if length > 0 else None
    is_dsh = tab["prefix"] == "/"
    conn = HTTPConnection(UPSTREAM_HOST, tab["port"], timeout=600)
    try:
        conn.request(handler.command, path, body=body, headers=headers)
        upstream = conn.getresponse()
    except OSError as exc:
        conn.close()
        handler.log_message('"unavailable" %s %s (%s)', tab["id"], path, exc)
        retry = "astroai-retry" in parse_qs(urlparse(handler.path).query)
        if retry:
            clear_tool_failure(tab)
        failed = tool_failed_log(tab)
        if failed:
            # Gave up: only "Try again" restarts it, never a background request
            # from a tab left open.
            if wants_tabs(handler, tab_route):
                page = inject_tabs(
                    failed_html(tab["label"], failed, f"{tab_href(tab)}?astroai-retry=1"),
                    "text/html",
                    tab["id"],
                )
                _send(handler, 503, page, "text/html; charset=utf-8")
            else:
                _send(handler, 503, b"Could not start.", "text/plain; charset=utf-8")
            return
        if is_dsh and is_index_path(handler.path):
            _send(handler, 200, STARTING_HTML, "text/html; charset=utf-8")
            return
        first = not tool_ran_before(tab)
        request_start(tab)
        page = unavailable_html(tab["label"], first_start=first)
        if wants_tabs(handler, tab_route):
            page = inject_tabs(page, "text/html", tab["id"])
        _send(handler, 503, page, "text/html; charset=utf-8")
        return

    ctype = upstream.getheader("Content-Type") or ""
    streaming = ctype.lower().startswith("text/event-stream") or (
        "text/event-stream" in handler.headers.get("Accept", "")
    )

    # A stale dsh cookie answers 401 on the index: drop it and re-run Connect.
    if is_dsh and upstream.status == 401 and is_index_path(handler.path):
        loc = index_token_redirect(path, None)
        if loc:
            upstream.read()
            conn.close()
            _redirect(handler, loc, expire_dsh_auth_cookies(handler.headers.get("Cookie")))
            handler.log_message('"auth-recovery" %s', handler.path)
            return

    head = handler.command == "HEAD"
    # Only HTML/JS/CSS is ever rewritten. Everything else (downloads, notebooks,
    # images) streams through, so a large file never sits in the proxy's memory.
    base_type = ctype.split(";", 1)[0].strip().lower()
    if not streaming and base_type not in REWRITE_TYPES:
        streaming = "passthrough"
    raw = b""
    if not streaming and not head:
        try:
            raw = upstream.read()
        except OSError as exc:  # includes a read timeout
            conn.close()
            handler.log_message('"upstream read failed" %s %s (%s)', tab["id"], path, exc)
            _send(handler, 502, b"Upstream read failed.", "text/plain; charset=utf-8")
            return
        if is_dsh:
            raw = rewrite_dsh_body(raw, ctype)
        elif tab["patch"] == "vscode" and 200 <= upstream.status < 300:
            raw = patch_vscode(raw, ctype)
        if 200 <= upstream.status < 300 and wants_tabs(handler, tab_route):
            raw = inject_tabs(raw, ctype, tab["id"])

    handler.send_response(upstream.status, upstream.reason)
    for key, value in upstream.getheaders():
        lk = key.lower()
        if lk in HOP_BY_HOP or lk == "host":
            continue
        if lk == "location":
            value = tab_location(tab, value)
        elif lk == "set-cookie" and is_dsh:
            value = rewrite_set_cookie(value)
        handler.send_header(key, value)
    for cookie in set_cookies or ():
        handler.send_header("Set-Cookie", cookie)
    if streaming == "passthrough":
        if upstream.getheader("Content-Length") is not None:
            handler.send_header("Content-Length", upstream.getheader("Content-Length"))
    elif streaming:
        handler.send_header("Cache-Control", "no-cache")
        handler.send_header("X-Accel-Buffering", "no")
    elif head:
        if upstream.getheader("Content-Length") is not None:
            handler.send_header("Content-Length", upstream.getheader("Content-Length"))
    else:
        handler.send_header("Content-Length", str(len(raw)))
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.close_connection = True

    try:
        if handler.command == "HEAD":
            return
        if not streaming:
            handler.wfile.write(raw)
            return
        size = 1 << 16 if streaming == "passthrough" else 8192
        while True:
            chunk = upstream.read1(size) if hasattr(upstream, "read1") else upstream.read(size)
            if not chunk:
                break
            handler.wfile.write(chunk)
            if streaming != "passthrough":
                handler.wfile.flush()
    except (BrokenPipeError, ConnectionResetError, TimeoutError):
        pass  # client gone, or an event stream idle past the upstream timeout
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# /ray/: the user's Ray dashboard, token added here
# ---------------------------------------------------------------------------

#: Never sent to Ray: Studio's own cookies and any caller credentials.
RAY_DROP_HEADERS = {"cookie", "authorization", "x-ray-authorization", "host", "x-forwarded-prefix"}
RAY_SAFE_METHODS = {"GET", "HEAD", "OPTIONS"}
#: Every /ray/ response: never framed (all CANFAR sessions share one origin).
NO_FRAME_HEADERS = (
    ("Content-Security-Policy", "frame-ancestors 'none'"),
    ("X-Frame-Options", "DENY"),
)


def ray_page(title: str, message: str, link: tuple[str, str] | None = None) -> bytes:
    action = (
        f"<p><a href='{html.escape(link[0])}' style='color:#8ab4ff'>{html.escape(link[1])}</a></p>"
        if link
        else ""
    )
    return (
        "<!DOCTYPE html><html><head><meta charset='utf-8'/>"
        "<meta name='viewport' content='width=device-width,initial-scale=1'/>"
        f"<title>{html.escape(title)}</title></head>"
        "<body style='margin:0;font:15px/1.5 system-ui,sans-serif;"
        "background:#0f1222;color:#e4e6f5'>"
        "<div style='max-width:620px;margin:18vh auto 0;padding:0 16px'>"
        f"<h1 style='font-size:20px;margin:0 0 8px'>{html.escape(title)}</h1>"
        f"<p style='color:#a6accd;margin:0 0 12px'>{html.escape(message)}</p>{action}"
        "</div></body></html>"
    ).encode()


def _send_ray(handler: BaseHTTPRequestHandler, status: int, body: bytes, ctype: str) -> None:
    handler.send_response(status)
    handler.send_header("Content-Type", ctype)
    handler.send_header("Cache-Control", "no-store")
    for key, value in NO_FRAME_HEADERS:
        handler.send_header(key, value)
    handler.send_header("Content-Length", str(len(body)))
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.close_connection = True
    if handler.command != "HEAD":
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            handler.wfile.write(body)


def _ray_problem(handler: BaseHTTPRequestHandler, status: int, title: str, message: str,
                 link: tuple[str, str] | None = None) -> None:
    accept = handler.headers.get("Accept") or ""
    if "text/html" in accept or not accept:
        _send_ray(handler, status, ray_page(title, message, link), "text/html; charset=utf-8")
    else:
        body = json.dumps({"error": title, "detail": message}).encode()
        _send_ray(handler, status, body, "application/json")


def ray_location(value: str, head: ray_head.Head) -> str:
    """Redirects from the dashboard stay under ``<prefix>/ray/``."""
    for base in (head.dashboard_url, f"http://{head.ip}"):
        if value.startswith(base + "/"):
            value = value[len(base) :]
            break
    if value.startswith("/") and not value.startswith("//"):
        return f"{PREFIX}{RAY_ROUTE}{value}"
    return value


def forward_ray(handler: BaseHTTPRequestHandler, rest: str, query: str) -> None:
    """Proxy ``/ray/<rest>`` to the head's dashboard with the Ray token."""
    head, why = ray_head.resolve()
    if head is None:
        _ray_problem(handler, 503, "No Ray cluster is running", why)
        return
    if why:  # contributed manager: its dashboard is on its own session page
        link = (
            (f"/session/contrib/{head.session_id}/dashboard/", "Open the cluster's dashboard")
            if head.session_id
            else None
        )
        _ray_problem(handler, 409, "Ray dashboard is on the manager's page", why, link)
        return
    token = ray_head.read_token()
    if not token:
        _ray_problem(
            handler,
            503,
            "No Ray token",
            "~/.ray/auth_token is missing or empty; the cluster manager creates it.",
        )
        return
    if handler.command not in RAY_SAFE_METHODS and not (
        ray_head.bearer_matches(handler.headers.get("X-Ray-Authorization"), token)
        or ray_head.bearer_matches(handler.headers.get("Authorization"), token)
    ):
        _ray_problem(
            handler,
            403,
            "Read-only",
            "Changes through /ray/ need the Ray token in an X-Ray-Authorization "
            "header; submit jobs with `ray job submit` or canfar lab instead.",
        )
        return

    path = urlunparse(("", "", rest or "/", "", query, ""))
    headers = {
        k: v
        for k, v in handler.headers.items()
        if k.lower() not in HOP_BY_HOP and k.lower() not in RAY_DROP_HEADERS
    }
    headers["Host"] = f"{head.ip}:{head.dashboard_port}"
    headers["Authorization"] = f"Bearer {token}"
    conn_hdr = handler.headers.get("Connection", "").lower()
    if "upgrade" in conn_hdr and handler.headers.get("Upgrade", "").lower() == "websocket":
        forward_websocket(handler, head.dashboard_port, path, headers, host=head.ip)
        return

    if "chunked" in handler.headers.get("Transfer-Encoding", "").lower():
        _send_ray(handler, 411, b"Send a Content-Length.", "text/plain; charset=utf-8")
        return
    try:
        length = int(handler.headers.get("Content-Length", "0") or "0")
    except ValueError:
        length = -1
    if length < 0:
        _send_ray(handler, 400, b"Bad Content-Length.", "text/plain; charset=utf-8")
        return
    body = handler.rfile.read(length) if length > 0 else None
    conn = HTTPConnection(head.ip, head.dashboard_port, timeout=300)
    try:
        conn.request(handler.command, path, body=body, headers=headers)
        upstream = conn.getresponse()
    except OSError as exc:
        conn.close()
        _ray_problem(
            handler,
            502,
            "Ray head not reachable",
            f"Cluster '{head.cluster}': {head.dashboard_url} did not answer ({exc}). "
            "The manager may be restarting; reload in a minute.",
        )
        return

    handler.send_response(upstream.status, upstream.reason)
    for key, value in upstream.getheaders():
        lk = key.lower()
        if lk in HOP_BY_HOP or lk in ("host", "set-cookie", "x-frame-options"):
            continue  # set-cookie: Ray's raw-token cookie (Path=/) never leaves
        if lk == "location":
            value = ray_location(value, head)
        handler.send_header(key, value)
    for key, value in NO_FRAME_HEADERS:
        handler.send_header(key, value)
    if upstream.getheader("Content-Length") is not None:
        handler.send_header("Content-Length", upstream.getheader("Content-Length"))
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.close_connection = True
    try:
        if handler.command == "HEAD":
            return
        while True:
            chunk = upstream.read1(1 << 16)
            if not chunk:
                break
            handler.wfile.write(chunk)
            handler.wfile.flush()
    except (BrokenPipeError, ConnectionResetError, TimeoutError):
        pass
    finally:
        conn.close()


class DshProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt: str, *args: Any) -> None:
        sys.stderr.write("dsh-proxy: %s\n" % (fmt % args))

    def _handle(self) -> None:
        # Only the session owner (CANFAR login cookie) or loopback gets past here.
        if not guard(self, GATE):
            return
        public = upstream_path(self.path)
        parsed = urlparse(public)
        route = parsed.path or "/"

        if route == STATUS_ROUTE:
            _send(self, 200, json.dumps(studio_status()).encode(), "application/json")
            return
        if route == LOGO_ROUTE and self.command in ("GET", "HEAD"):
            try:
                body = Path(LOGO_FILE).read_bytes()
            except OSError:
                _send(self, 404, b"no logo", "text/plain")
                return
            self.send_response(200)
            self.send_header("Content-Type", "image/png")
            self.send_header("Cache-Control", "max-age=86400")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
            return
        if route == ASSET_ROUTE and self.command in ("GET", "HEAD"):
            self.send_response(200)
            body = TABS_JS.encode()
            self.send_header("Content-Type", "text/javascript; charset=utf-8")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
            return

        if route == RAY_ROUTE or route.startswith(RAY_ROUTE + "/"):
            if route == RAY_ROUTE:
                query = f"?{parsed.query}" if parsed.query else ""
                _redirect(self, f"{PREFIX}{RAY_ROUTE}/{query}")
                return
            forward_ray(self, route[len(RAY_ROUTE) :], parsed.query)
            return

        tab = match_tab(route)
        if tab["prefix"] == "/":
            if self.command in ("GET", "HEAD"):
                loc = index_token_redirect(self.path, self.headers.get("Cookie"))
                if loc is not None:
                    _redirect(self, loc)
                    return
                if (
                    is_index_path(self.path)
                    and not has_dsh_auth_cookie(self.headers.get("Cookie"))
                    and not read_launch_token()
                    and not tool_failed_log(tab)  # forward() shows "could not start"
                ):
                    _send(self, 200, STARTING_HTML, "text/html; charset=utf-8")
                    return
            extra: list[str] = []
            if (
                self.command == "GET"
                and is_index_path(self.path)
                and has_dsh_auth_cookie(self.headers.get("Cookie"))
                and self.headers.get("Sec-Fetch-Dest", "document") == "document"
            ):
                loc, remember = onboarding_redirect(self)
                if loc:
                    _redirect(self, loc, [onboarded_cookie()])
                    return
                if remember:
                    extra.append(onboarded_cookie())
            forward(self, tab, public, tab_route=route, set_cookies=extra)
            return

        p = tab["prefix"]
        if route == p:
            query = f"?{parsed.query}" if parsed.query else ""
            _redirect(self, f"{PREFIX}{p}/{query}")
            return
        rest = route[len(p) :] or "/"
        if tab["strip"]:
            target = urlunparse(("", "", rest, "", parsed.query, ""))
        else:
            target = f"{PREFIX}{public}"
        forward(self, tab, target, tab_route=rest)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = do_OPTIONS = _handle  # noqa: N815


GATE = OwnerGate()


def main() -> int:
    sys.stderr.write(f"dsh-proxy: {GATE.describe()}\n")
    server = ThreadingHTTPServer(("0.0.0.0", PUBLIC_PORT), DshProxyHandler)
    server.daemon_threads = True
    routes = " ".join(f"{t['prefix']}→:{t['port']}" for t in TABS)
    sys.stderr.write(
        f"dsh-proxy: listening 0.0.0.0:{PUBLIC_PORT} {routes} prefix={PREFIX or '(none)'}\n"
    )
    with contextlib.suppress(KeyboardInterrupt):
        server.serve_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
