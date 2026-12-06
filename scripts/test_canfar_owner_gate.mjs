// canfar-owner-gate.mjs against a stub CADC whoami and login (Docker-free).
// node scripts/test_canfar_owner_gate.mjs
import assert from "node:assert/strict";
import http from "node:http";
import {
  MAX_FAILURES,
  OwnerGate,
  cookieValues,
  guardRequest,
  isLoopback,
  sessionOwner,
  sessionPrefix,
  ssoCookie,
} from "./canfar-owner-gate.mjs";

const USERS = { good: "alice", other: "mallory" };
const TOKENS = { "tok-alice": "alice", "tok-mallory": "mallory" };
const PASSWORDS = { "alice:pw-alice": "tok-alice", "alice:pw-bad-token": "tok-mallory" };
const calls = [];
const logins = [];
const stub = http.createServer((req, res) => {
  if (req.method === "POST") {
    let raw = "";
    req.on("data", (c) => (raw += c));
    req.on("end", () => {
      const f = new URLSearchParams(raw);
      logins.push(f.get("username"));
      const tok = PASSWORDS[`${f.get("username")}:${f.get("password")}`];
      res.writeHead(f.get("password") === "boom" ? 500 : tok ? 200 : 401);
      res.end(tok || "");
    });
    return;
  }
  const auth = req.headers.authorization || "";
  if (auth.startsWith("Bearer ")) {
    const u = TOKENS[auth.slice(7)];
    res.writeHead(u ? 302 : 401, u ? { Location: `https://x.example/ac/users/${u}` } : {});
    res.end();
    return;
  }
  const value = (req.headers.cookie || "").split("CADC_SSO=")[1] || "";
  calls.push(value);
  if (value === "boom") res.writeHead(500);
  else if (USERS[value]) res.writeHead(302, { Location: `https://x.example/ac/users/${USERS[value]}?idType=http` });
  else res.writeHead(401);
  res.end();
});
await new Promise((r) => stub.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${stub.address().port}`;
const url = `${base}/ac/whoami`;
const loginUrl = `${base}/ac/login`;
const REMOTE = "::ffff:10.224.0.252";
const PFX = "/session/contrib/abc123";
const gate = (o = {}) => new OwnerGate({ owner: "alice", whoamiUrl: url, loginUrl, prefix: PFX, env: {}, ...o });

assert.equal(sessionOwner({ skaha_username: "alice", HOME: "/arc/home/bob" }), "alice");
assert.equal(sessionOwner({ HOME: "/arc/home/bob" }), "bob");
assert.equal(sessionOwner({ HOME: "/home/bob" }), null);
assert.equal(sessionPrefix({ skaha_sessionid: "abc123" }), PFX);
assert.equal(sessionPrefix({ skaha_sessionid: "../x" }), "");
assert.ok(isLoopback("::ffff:127.0.0.1") && isLoopback("::1") && !isLoopback(REMOTE));
assert.equal(ssoCookie("x=1; CADC_SSO=abc; y=2"), "abc");
assert.deepEqual(cookieValues("a=1; CADC_SSO=x; CADC_SSO=y", "CADC_SSO"), ["x", "y"]);

const g = gate();
assert.equal(await g.check("127.0.0.1", undefined), 200);
assert.equal(await g.check(REMOTE, undefined), 401);
assert.equal(await g.check(REMOTE, "CADC_SSO=good"), 200);
assert.equal(await g.check(REMOTE, "CADC_SSO=other"), 401);
assert.equal(await g.check(REMOTE, "CADC_SSO=nope"), 401);
assert.equal(await g.check(REMOTE, "CADC_SSO=good; CADC_SSO=nope"), 200);
calls.length = 0;
await Promise.all([1, 2, 3].map(() => g.check(REMOTE, "CADC_SSO=good")));
assert.deepEqual(calls, [], "cached verdicts never call whoami");
assert.equal(await g.check(REMOTE, "CADC_SSO=boom"), 503);
assert.equal(await gate({ whoamiUrl: "http://127.0.0.1:9/ac/whoami" }).check(REMOTE, "CADC_SSO=good"), 503);
assert.equal(await gate({ owner: null }).check(REMOTE, "CADC_SSO=good"), 503);
assert.equal(await new OwnerGate({ owner: "alice", whoamiUrl: url, env: { CANFAR_OWNER_GATE: "off" } }).check(REMOTE), 200);

// Login form through guardRequest on a real server.
const lg = gate();
const front = http.createServer(async (req, res) => {
  const pathname = new URL(req.url, "http://x").pathname;
  if (!(await guardRequest(lg, req, res, pathname))) return;
  res.writeHead(200);
  res.end("tool");
});
await new Promise((r) => front.listen(0, "127.0.0.1", r));
const fbase = `http://127.0.0.1:${front.address().port}`;
// The front sees 127.0.0.1; pretend it is remote.
const realCheck = lg.check.bind(lg);
lg.check = (_addr, cookie) => realCheck(REMOTE, cookie);
const post = (fields, headers = {}) =>
  fetch(`${fbase}${PFX}/_canfar/login`, {
    method: "POST",
    redirect: "manual",
    headers: { "Content-Type": "application/x-www-form-urlencoded", ...headers },
    body: new URLSearchParams(fields).toString(),
  });

let r = await fetch(`${fbase}${PFX}/`);
let page = await r.text();
assert.equal(r.status, 401);
assert.ok(page.includes('name="password"') && page.includes(`action="${PFX}/_canfar/login"`) && page.includes('value="alice"'));

r = await post({ username: "alice", password: "pw-alice", next: `${PFX}/x` }, { "X-Forwarded-Proto": "https" });
assert.equal(r.status, 303);
assert.equal(r.headers.get("location"), `${PFX}/x`);
const setCookie = r.headers.get("set-cookie");
assert.ok(setCookie.startsWith("canfar_gate=") && setCookie.includes(`Path=${PFX};`));
assert.ok(setCookie.includes("HttpOnly") && setCookie.includes("Secure") && !setCookie.includes("tok-alice"));
const session = setCookie.split(";")[0];
r = await fetch(`${fbase}${PFX}/`, { headers: { Cookie: session } });
assert.equal(r.status, 200);
assert.equal(await r.text(), "tool");
assert.equal((await fetch(`${fbase}${PFX}/`, { headers: { Cookie: "canfar_gate=forged" } })).status, 401);
r = await fetch(`${fbase}${PFX}/_canfar/logout`, { headers: { Cookie: session }, redirect: "manual" });
assert.equal(r.status, 303);
assert.ok(r.headers.get("set-cookie").includes("Max-Age=0"));
assert.equal((await fetch(`${fbase}${PFX}/`, { headers: { Cookie: session } })).status, 401);

logins.length = 0;
r = await post({ username: "mallory", password: "pw-mallory" });
assert.equal(r.status, 403);
assert.deepEqual(logins, [], "another user's name never reaches CADC");
r = await post({ username: "alice", password: "pw-bad-token" });
assert.equal(r.status, 401);
assert.equal(r.headers.get("set-cookie"), null);
assert.equal((await post({ username: "alice", password: "boom" })).status, 503);
assert.equal((await post({ username: "alice", password: "pw-alice" }, { Origin: "https://evil.example" })).status, 403);
for (let i = 0; i < MAX_FAILURES; i++) assert.equal((await post({ username: "alice", password: "wrong" })).status, 401);
logins.length = 0;
assert.equal((await post({ username: "alice", password: "pw-alice" })).status, 429);
assert.deepEqual(logins, []);

for (const bad of [null, "", "https://evil.example/", "//evil.example/", "/other/", `${PFX}x/`, `${PFX}/_canfar/login`, "/\\evil"]) {
  assert.equal(lg.safeNext(bad), `${PFX}/`, String(bad));
}
assert.ok(!lg.loginPage("", '"><script>alert(1)</script>').includes("<script>alert"));

front.close();
stub.close();
console.log("canfar-owner-gate.mjs: all checks passed");
