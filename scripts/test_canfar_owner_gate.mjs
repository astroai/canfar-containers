// canfar-owner-gate.mjs against a stub whoami (Docker-free).
// node scripts/test_canfar_owner_gate.mjs
import assert from "node:assert/strict";
import http from "node:http";
import { OwnerGate, isLoopback, sessionOwner, ssoCookie } from "./canfar-owner-gate.mjs";

const USERS = { good: "alice", other: "mallory" };
const calls = [];
const stub = http.createServer((req, res) => {
  const value = (req.headers.cookie || "").split("CADC_SSO=")[1] || "";
  calls.push(value);
  if (value === "boom") res.writeHead(500);
  else if (USERS[value]) res.writeHead(302, { Location: `https://x.example/ac/users/${USERS[value]}?idType=http` });
  else res.writeHead(401);
  res.end();
});
await new Promise((r) => stub.listen(0, "127.0.0.1", r));
const url = `http://127.0.0.1:${stub.address().port}/ac/whoami`;
const REMOTE = "::ffff:10.224.0.252";
const gate = (o = {}) => new OwnerGate({ owner: "alice", whoamiUrl: url, env: {}, ...o });

assert.equal(sessionOwner({ skaha_username: "alice", HOME: "/arc/home/bob" }), "alice");
assert.equal(sessionOwner({ HOME: "/arc/home/bob" }), "bob");
assert.equal(sessionOwner({ HOME: "/home/bob" }), null);
assert.ok(isLoopback("::ffff:127.0.0.1") && isLoopback("::1") && !isLoopback(REMOTE));
assert.equal(ssoCookie("x=1; CADC_SSO=abc; y=2"), "abc");

const g = gate();
assert.equal(await g.check("127.0.0.1", undefined), 200);
assert.equal(await g.check(REMOTE, undefined), 401);
assert.equal(await g.check(REMOTE, "CADC_SSO=good"), 200);
assert.equal(await g.check(REMOTE, "CADC_SSO=other"), 401);
assert.equal(await g.check(REMOTE, "CADC_SSO=nope"), 401);
calls.length = 0;
await Promise.all([1, 2, 3].map(() => g.check(REMOTE, "CADC_SSO=good")));
assert.deepEqual(calls, [], "cached verdicts never call whoami");
assert.equal(await g.check(REMOTE, "CADC_SSO=boom"), 503);
assert.equal(await gate({ whoamiUrl: "http://127.0.0.1:9/ac/whoami" }).check(REMOTE, "CADC_SSO=good"), 503);
assert.equal(await gate({ owner: null }).check(REMOTE, "CADC_SSO=good"), 503);
assert.equal(await new OwnerGate({ owner: "alice", whoamiUrl: url, env: { CANFAR_OWNER_GATE: "off" } }).check(REMOTE), 200);

stub.close();
console.log("canfar-owner-gate.mjs: all checks passed");
