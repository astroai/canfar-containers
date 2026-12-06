// Owner gate for the terminal image's :5000 front (ghostty-web server).
// Same rules as scripts/lib/canfar_owner_gate.py (docs/SECURITY.md): a request
// that does not come from loopback needs the owner's login, either the gate's
// own cookie (canfar_gate, set by its login form after CADC confirms the
// owner's password) or a CADC_SSO cookie checked with CADC's whoami (302 to
// /ac/users/<owner>). Anything else is refused. CADC_SSO verdicts are cached
// 5 min (allowed) or 30 s (refused) by the SHA-256 of the cookie; whoami
// errors are not cached (503).

import crypto from "node:crypto";
import http from "node:http";
import https from "node:https";

export const COOKIE_NAME = "CADC_SSO";
export const GATE_COOKIE = "canfar_gate";
export const HEALTH_SUFFIX = "/_canfar/healthz";
export const LOGIN_SUFFIX = "/_canfar/login";
export const LOGOUT_SUFFIX = "/_canfar/logout";
const DEFAULT_WHOAMI_URL = "https://cadc-west-01.canfar.net/ac/whoami";
const DEFAULT_LOGIN_URL = "https://cadc-west-01.canfar.net/ac/login";
const PORTAL_URL = "https://www.canfar.net/science-portal";
const ALLOW_TTL_MS = 300_000;
const DENY_TTL_MS = 30_000;
const WHOAMI_TIMEOUT_MS = 10_000;
const LOGIN_TIMEOUT_MS = 20_000;
const SESSION_TTL_S = 7 * 86400;
export const MAX_FAILURES = 5;
const FAILURE_WINDOW_MS = 300_000;
const MAX_FORM_BYTES = 8192;
const USER_RE = /^[A-Za-z0-9][A-Za-z0-9._@-]{0,63}$/;
const SID_RE = /^[A-Za-z0-9]{1,64}$/;
const STYLE =
  "body{font-family:system-ui,sans-serif;max-width:26rem;margin:12vh auto;padding:0 1rem;color:#222}" +
  "h1{font-size:1.4rem}label{display:block;margin:.8rem 0 .2rem}" +
  "input{box-sizing:border-box;width:100%;padding:.5rem;font-size:1rem}" +
  "button{margin-top:1rem;padding:.5rem 1.2rem;font-size:1rem}" +
  ".err{color:#a00}.note{color:#555;font-size:.9rem}a{color:#0b5cad}";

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

export function sessionPrefix(env = process.env) {
  const sid = (env.skaha_sessionid || "").trim();
  return SID_RE.test(sid) ? `/session/contrib/${sid}` : "";
}

// Every non-empty value of cookie `name` (browsers may send several).
export function cookieValues(header, name) {
  const out = [];
  if (!header) return out;
  for (const part of String(header).split(";")) {
    const i = part.indexOf("=");
    if (i < 0) continue;
    if (part.slice(0, i).trim() === name && part.slice(i + 1).trim()) out.push(part.slice(i + 1).trim());
  }
  return out;
}

export function ssoCookie(header) {
  const v = cookieValues(header, COOKIE_NAME);
  return v.length ? v[v.length - 1] : null;
}

const sha256 = (v) => crypto.createHash("sha256").update(v).digest("hex");
const esc = (v) =>
  String(v).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[c]);

function fetchRaw(url, { method = "GET", headers = {}, body, timeout }) {
  // { status, location, text } or { error }
  return new Promise((resolve) => {
    let u;
    try {
      u = new URL(url);
    } catch {
      resolve({ error: "bad URL" });
      return;
    }
    const lib = u.protocol === "https:" ? https : http;
    const req = lib.request(u, { method, headers, timeout }, (res) => {
      const chunks = [];
      let size = 0;
      res.on("data", (c) => {
        size += c.length;
        if (size <= 65536) chunks.push(c);
      });
      res.on("end", () =>
        resolve({
          status: res.statusCode || 0,
          location: res.headers.location,
          text: Buffer.concat(chunks).toString("latin1").trim(),
        }),
      );
      res.on("error", (err) => resolve({ error: err.code || err.message }));
    });
    req.on("timeout", () => req.destroy(new Error("timeout")));
    req.on("error", (err) => resolve({ error: err.code || err.message }));
    req.end(body);
  });
}

export class OwnerGate {
  constructor({ owner, whoamiUrl, loginUrl, prefix, enabled, env = process.env } = {}) {
    this.owner = owner !== undefined ? owner : sessionOwner(env);
    this.whoamiUrl = whoamiUrl || env.CANFAR_WHOAMI_URL || DEFAULT_WHOAMI_URL;
    this.loginUrl = loginUrl || env.CANFAR_LOGIN_URL || DEFAULT_LOGIN_URL;
    this.prefix = prefix !== undefined ? prefix : sessionPrefix(env);
    this.sessions = new Map();
    this.failures = [];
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
    return `owner gate: only ${this.owner} (login form or CADC_SSO, checked at ${this.whoamiUrl})`;
  }

  get cookiePath() {
    return this.prefix || "/";
  }

  // Resolves to 200 (go on), 401 or 503.
  async check(remoteAddress, cookieHeader) {
    if (!this.enabled || isLoopback(remoteAddress)) return 200;
    if (!this.owner) return 503;
    const now = Date.now();
    for (const v of cookieValues(cookieHeader, GATE_COOKIE)) {
      const exp = this.sessions.get(sha256(v));
      if (exp && exp > now) return 200;
    }
    let unavailable = false;
    for (const v of cookieValues(cookieHeader, COOKIE_NAME).reverse()) {
      const verdict = await this.checkSso(v);
      if (verdict === 200) return 200;
      unavailable = unavailable || verdict === 503;
    }
    return unavailable ? 503 : 401;
  }

  async checkSso(value) {
    const key = sha256(value);
    const hit = this.cache.get(key);
    if (hit && hit.expires > Date.now()) return hit.ok ? 200 : 401;
    let pending = this.inflight.get(key);
    if (!pending) {
      pending = this.whoami({ Cookie: `${COOKIE_NAME}=${value}` }).finally(() => this.inflight.delete(key));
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
  async whoami(headers) {
    const r = await fetchRaw(this.whoamiUrl, { headers, timeout: WHOAMI_TIMEOUT_MS });
    if (r.error) {
      console.error(`owner gate: whoami unreachable (${r.error})`);
      return null;
    }
    if ((r.status === 302 || r.status === 303) && r.location) {
      try {
        const p = new URL(r.location, this.whoamiUrl).pathname.replace(/\/+$/, "");
        return p === `/ac/users/${this.owner}`;
      } catch {
        return false;
      }
    }
    if (r.status >= 500) {
      console.error(`owner gate: whoami answered ${r.status}`);
      return null;
    }
    return false;
  }

  // { status, value, message }: status 200 with a fresh cookie value when CADC
  // confirms the owner's password.
  async login(username, password) {
    if (!this.enabled || !this.owner) return { status: 503, message: "This session cannot check logins." };
    if (String(username || "").trim().toLowerCase() !== this.owner.toLowerCase()) {
      console.error("owner gate: login refused (not the session owner)");
      return { status: 403, message: `This session belongs to another CANFAR user. Log in as ${this.owner}.` };
    }
    if (!password) return { status: 401, message: "Enter your CANFAR password." };
    const now = Date.now();
    this.failures = this.failures.filter((t) => t > now - FAILURE_WINDOW_MS);
    if (this.failures.length >= MAX_FAILURES) {
      console.error("owner gate: login refused (too many failed attempts)");
      return { status: 429, message: "Too many failed attempts. Wait a few minutes, then try again." };
    }
    const unavailable = { status: 503, message: "CANFAR's login service is not answering. Try again in a minute." };
    const r = await fetchRaw(this.loginUrl, {
      method: "POST",
      headers: { "Content-Type": "application/x-www-form-urlencoded" },
      body: new URLSearchParams({ username: this.owner, password }).toString(),
      timeout: LOGIN_TIMEOUT_MS,
    });
    if (r.error) {
      console.error(`owner gate: login service unreachable (${r.error})`);
      return unavailable;
    }
    if (r.status === 401 || r.status === 403) {
      this.failures.push(Date.now());
      console.error(`owner gate: login failed (CADC answered ${r.status})`);
      return { status: 401, message: "Wrong username or password." };
    }
    if (r.status >= 500) {
      console.error(`owner gate: login service answered ${r.status}`);
      return unavailable;
    }
    if (r.status !== 200 || !/^[\x21-\x7e]{1,8192}$/.test(r.text)) {
      const code = r.status === 200 ? 0 : r.status;
      console.error(`owner gate: login failed (unexpected CADC answer ${code})`);
      return { status: 502, message: `CANFAR's login service gave an unexpected answer (${code}).` };
    }
    const verdict = await this.whoami({ Authorization: `Bearer ${r.text}` });
    if (verdict === null) return unavailable;
    if (!verdict) {
      console.error("owner gate: login failed (whoami did not confirm the owner)");
      return { status: 401, message: "CANFAR did not confirm this login." };
    }
    const value = crypto.randomBytes(32).toString("base64url");
    const t = Date.now();
    for (const [k, exp] of this.sessions) if (exp <= t) this.sessions.delete(k);
    this.sessions.set(sha256(value), t + SESSION_TTL_S * 1000);
    console.error("owner gate: login ok");
    return { status: 200, value, message: "" };
  }

  logout(cookieHeader) {
    for (const v of cookieValues(cookieHeader, GATE_COOKIE)) this.sessions.delete(sha256(v));
  }

  // Where to go after logging in: a path inside this session only.
  safeNext(target) {
    const home = `${this.prefix}/`;
    if (!target || !target.startsWith("/") || target.startsWith("//")) return home;
    if (target.includes("\\") || /[\x00-\x20\x7f]/.test(target)) return home;
    const p = target.split(/[?#]/)[0];
    if (this.prefix && !(p === this.prefix || p.startsWith(`${this.prefix}/`))) return home;
    if (p.endsWith(LOGIN_SUFFIX) || p.endsWith(LOGOUT_SUFFIX)) return home;
    return target;
  }

  loginPage(message = "", next = null) {
    const err = message ? `<p class="err" role="alert">${esc(message)}</p>` : "";
    return `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>Log in to CANFAR</title>
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="referrer" content="no-referrer">
<style>${STYLE}</style></head><body>
<h1>Log in to CANFAR</h1>
<p>This session only opens for its owner.</p>
${err}<form method="post" action="${esc(this.prefix + LOGIN_SUFFIX)}">
<input type="hidden" name="next" value="${esc(this.safeNext(next))}">
<label for="u">CANFAR username</label>
<input id="u" name="username" value="${esc(this.owner || "")}" autocomplete="username" required>
<label for="p">Password</label>
<input id="p" name="password" type="password" autocomplete="current-password" required autofocus>
<button type="submit">Log in</button>
</form>
<p class="note">Your password goes only to CANFAR's login service and is not stored.
This browser stays logged in to this session for 7 days.
<a href="${PORTAL_URL}">CANFAR Science Portal</a></p>
</body></html>
`;
  }

  page(status, next = null) {
    if (status === 401) return this.loginPage("", next);
    return this.enabled && !this.owner ? OWNER_UNKNOWN_HTML : UNAVAILABLE_HTML;
  }
}

const HEADERS = {
  "Content-Type": "text/html; charset=utf-8",
  "Cache-Control": "no-store",
  "X-Frame-Options": "DENY",
  Connection: "close",
};

export function gateCookieHeader(gate, value, secure, maxAge = SESSION_TTL_S) {
  const attrs = [`${GATE_COOKIE}=${value}`, `Path=${gate.cookiePath}`, `Max-Age=${maxAge}`, "HttpOnly", "SameSite=Lax"];
  if (secure) attrs.push("Secure");
  return attrs.join("; ");
}

const isHttps = (req) => String(req.headers["x-forwarded-proto"] || "").split(",")[0].trim().toLowerCase() === "https";

function sameOrigin(req) {
  const origin = req.headers.origin;
  if (!origin || origin === "null") return ["same-origin", "none"].includes(req.headers["sec-fetch-site"] || "same-origin");
  const host = String(req.headers["x-forwarded-host"] || req.headers.host || "").split(",")[0].trim().toLowerCase();
  try {
    return new URL(origin).host.toLowerCase() === host;
  } catch {
    return false;
  }
}

function readBody(req, limit) {
  return new Promise((resolve) => {
    const chunks = [];
    let size = 0;
    req.on("data", (c) => {
      size += c.length;
      if (size > limit) {
        resolve(null);
        req.destroy();
      } else chunks.push(c);
    });
    req.on("end", () => resolve(Buffer.concat(chunks).toString("utf8")));
    req.on("error", () => resolve(null));
  });
}

async function handleLogin(gate, req, res) {
  if (req.method === "GET" || req.method === "HEAD") {
    const next = new URL(req.url || "/", "http://x").searchParams.get("next");
    res.writeHead(200, HEADERS);
    res.end(req.method === "HEAD" ? undefined : gate.loginPage("", next));
    return;
  }
  if (req.method !== "POST") {
    res.writeHead(405, { Allow: "GET, POST", Connection: "close" });
    res.end();
    return;
  }
  const raw = await readBody(req, MAX_FORM_BYTES);
  if (raw === null) {
    res.writeHead(413, { Connection: "close" });
    res.end();
    return;
  }
  const form = new URLSearchParams(raw);
  const next = form.get("next");
  if (!sameOrigin(req)) {
    res.writeHead(403, HEADERS);
    res.end(gate.loginPage("Log in from this page.", next));
    return;
  }
  const r = await gate.login(form.get("username"), form.get("password"));
  if (r.status !== 200) {
    res.writeHead(r.status, HEADERS);
    res.end(gate.loginPage(r.message, next));
    return;
  }
  res.writeHead(303, {
    Location: gate.safeNext(next),
    "Set-Cookie": gateCookieHeader(gate, r.value, isHttps(req)),
    "Cache-Control": "no-store",
    Connection: "close",
  });
  res.end();
}

// HTTP: true to go on; otherwise the reply is sent.
export async function guardRequest(gate, req, res, pathname) {
  if (pathname.endsWith(HEALTH_SUFFIX) && (req.method === "GET" || req.method === "HEAD")) {
    res.writeHead(200, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" });
    res.end("ok\n");
    return false;
  }
  if (gate.enabled && pathname.endsWith(LOGIN_SUFFIX)) {
    await handleLogin(gate, req, res);
    return false;
  }
  if (gate.enabled && pathname.endsWith(LOGOUT_SUFFIX)) {
    gate.logout(req.headers.cookie);
    res.writeHead(303, {
      Location: gate.prefix + LOGIN_SUFFIX,
      "Set-Cookie": gateCookieHeader(gate, "", isHttps(req), 0),
      "Cache-Control": "no-store",
      Connection: "close",
    });
    res.end();
    return false;
  }
  const status = await gate.check(req.socket.remoteAddress, req.headers.cookie);
  if (status === 200) return true;
  res.writeHead(status, HEADERS);
  res.end(req.method === "HEAD" ? undefined : gate.page(status, req.method === "GET" ? req.headers["x-replaced-path"] || req.url : null));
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
