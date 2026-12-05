// Owner gate for the terminal image's :5000 front (ghostty-web server).
// Same rules as scripts/lib/canfar_owner_gate.py (docs/SECURITY.md): a request
// that does not come from loopback needs the owner's CANFAR login cookie
// (CADC_SSO), checked with CADC's whoami (302 to /ac/users/<owner>); anything
// else is refused. Allowed verdicts are cached 5 min, refused ones 30 s, by
// the SHA-256 of the cookie; whoami errors are not cached (503).

import crypto from "node:crypto";
import http from "node:http";
import https from "node:https";

export const COOKIE_NAME = "CADC_SSO";
export const HEALTH_SUFFIX = "/_canfar/healthz";
const DEFAULT_WHOAMI_URL = "https://cadc-west-01.canfar.net/ac/whoami";
const PORTAL_URL = "https://www.canfar.net/science-portal";
const ALLOW_TTL_MS = 300_000;
const DENY_TTL_MS = 30_000;
const WHOAMI_TIMEOUT_MS = 10_000;
const USER_RE = /^[A-Za-z0-9][A-Za-z0-9._@-]{0,63}$/;

export const LOGIN_HTML = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Log in to CANFAR</title>
<meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body style="font-family:system-ui,sans-serif;max-width:36rem;margin:15vh auto;padding:0 1rem">
<h1>Log in to CANFAR, then reload</h1>
<p>This session only opens for its owner, logged in to CANFAR in this browser.</p>
<p><a href="${PORTAL_URL}">Open the CANFAR Science Portal</a> to log in, then reload this page.</p>
</body></html>
`;
const UNAVAILABLE_HTML = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Login check unavailable</title></head>
<body style="font-family:system-ui,sans-serif;max-width:36rem;margin:15vh auto;padding:0 1rem">
<h1>Cannot check your CANFAR login right now</h1>
<p>Reload in a minute. If it persists, CANFAR's login service may be down.</p>
</body></html>
`;
const OWNER_UNKNOWN_HTML = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Session owner unknown</title></head>
<body style="font-family:system-ui,sans-serif;max-width:36rem;margin:15vh auto;padding:0 1rem">
<h1>This session does not know its owner</h1>
<p>It refuses every connection. Start a new session from the CANFAR Science Portal.</p>
</body></html>
`;

export function sessionOwner(env = process.env) {
  let name = (env.skaha_username || "").trim();
  if (!name) {
    const m = /^\/arc\/home\/([^/]+)\/?$/.exec(env.HOME || "");
    name = m ? m[1] : "";
  }
  return USER_RE.test(name) ? name : null;
}

export function isLoopback(addr) {
  const a = String(addr || "").replace(/^::ffff:/, "");
  return a === "::1" || /^127\./.test(a);
}

export function ssoCookie(header) {
  if (!header) return null;
  let value = null;
  for (const part of String(header).split(";")) {
    const i = part.indexOf("=");
    if (i < 0) continue;
    if (part.slice(0, i).trim() === COOKIE_NAME && part.slice(i + 1).trim()) {
      value = part.slice(i + 1).trim();
    }
  }
  return value;
}

export class OwnerGate {
  constructor({ owner, whoamiUrl, enabled, env = process.env } = {}) {
    this.owner = owner !== undefined ? owner : sessionOwner(env);
    this.whoamiUrl = whoamiUrl || env.CANFAR_WHOAMI_URL || DEFAULT_WHOAMI_URL;
    this.enabled =
      enabled !== undefined
        ? enabled
        : !["off", "0", "false", "no"].includes((env.CANFAR_OWNER_GATE || "").trim().toLowerCase());
    this.cache = new Map();
    this.inflight = new Map();
  }

  describe() {
    if (!this.enabled) return "owner gate OFF (CANFAR_OWNER_GATE=off): every caller reaches the terminal";
    if (!this.owner) {
      return "owner gate: session owner unknown (no skaha_username, HOME not /arc/home/<user>); refusing every remote request";
    }
    return `owner gate: only ${this.owner} (CADC_SSO checked at ${this.whoamiUrl})`;
  }

  // Resolves to 200 (go on), 401 or 503.
  async check(remoteAddress, cookieHeader) {
    if (!this.enabled || isLoopback(remoteAddress)) return 200;
    if (!this.owner) return 503;
    const value = ssoCookie(cookieHeader);
    if (!value) return 401;
    const key = crypto.createHash("sha256").update(value).digest("hex");
    const hit = this.cache.get(key);
    if (hit && hit.expires > Date.now()) return hit.ok ? 200 : 401;
    let pending = this.inflight.get(key);
    if (!pending) {
      pending = this.whoami(value).finally(() => this.inflight.delete(key));
      this.inflight.set(key, pending);
    }
    const ok = await pending;
    if (ok === null) return 503;
    this.cache.set(key, { ok, expires: Date.now() + (ok ? ALLOW_TTL_MS : DENY_TTL_MS) });
    if (this.cache.size > 4096) {
      const now = Date.now();
      for (const [k, v] of this.cache) if (v.expires <= now) this.cache.delete(k);
    }
    return ok ? 200 : 401;
  }

  // true: the owner's login; false: not; null: whoami unusable.
  whoami(value) {
    return new Promise((resolve) => {
      let url;
      try {
        url = new URL(this.whoamiUrl);
      } catch {
        resolve(null);
        return;
      }
      const lib = url.protocol === "https:" ? https : http;
      const req = lib.request(
        url,
        { method: "GET", headers: { Cookie: `${COOKIE_NAME}=${value}` }, timeout: WHOAMI_TIMEOUT_MS },
        (res) => {
          res.resume();
          const status = res.statusCode || 0;
          const location = res.headers.location;
          if ((status === 302 || status === 303) && location) {
            let p = "";
            try {
              p = new URL(location, url).pathname.replace(/\/+$/, "");
            } catch {
              resolve(false);
              return;
            }
            resolve(p === `/ac/users/${this.owner}`);
          } else if (status >= 500) {
            console.error(`owner gate: whoami answered ${status}`);
            resolve(null);
          } else {
            resolve(false);
          }
        },
      );
      req.on("timeout", () => req.destroy(new Error("timeout")));
      req.on("error", (err) => {
        console.error(`owner gate: whoami unreachable (${err.code || err.message})`);
        resolve(null);
      });
      req.end();
    });
  }

  page(status) {
    if (status === 401) return LOGIN_HTML;
    return this.enabled && !this.owner ? OWNER_UNKNOWN_HTML : UNAVAILABLE_HTML;
  }
}

const HEADERS = {
  "Content-Type": "text/html; charset=utf-8",
  "Cache-Control": "no-store",
  "X-Frame-Options": "DENY",
  Connection: "close",
};

// HTTP: true to go on; otherwise the reply is sent.
export async function guardRequest(gate, req, res, pathname) {
  if (pathname.endsWith(HEALTH_SUFFIX) && (req.method === "GET" || req.method === "HEAD")) {
    res.writeHead(200, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" });
    res.end("ok\n");
    return false;
  }
  const status = await gate.check(req.socket.remoteAddress, req.headers.cookie);
  if (status === 200) return true;
  res.writeHead(status, HEADERS);
  res.end(req.method === "HEAD" ? undefined : gate.page(status));
  return false;
}

// WebSocket upgrade: true to go on; otherwise the socket gets the refusal.
export async function guardUpgrade(gate, req, socket) {
  const status = await gate.check(req.socket.remoteAddress, req.headers.cookie);
  if (status === 200) return true;
  const reason = status === 401 ? "Unauthorized" : "Service Unavailable";
  socket.end(`HTTP/1.1 ${status} ${reason}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`);
  return false;
}
