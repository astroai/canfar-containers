# Session access: the owner gate

Who can reach a contributed session (`studio`, `improc-studio`,
`specproc-studio`, `terminal`, `openscience`, `openresearch`), and how the
images keep everyone else out.

## Why the images check access themselves

Measured on CANFAR (December 2026, `studio:latest`, sessions since deleted):

- **Skaha's ingress does not authenticate.** `https://workloads.canfar.net/session/contrib/<id>/`
  answered without any cookie or certificate: `/` redirected to the dsh launch
  token, `/lab/` and `/terminal/` returned 200, and a WebSocket to
  `/terminal/ws` gave a shell as the session's user. The session ID was the
  only secret.
- **No identity reaches the pod.** The ingress (Traefik) adds only
  `X-Forwarded-For`, `X-Real-Ip`, `X-Forwarded-Host/Proto/Port/Server`,
  `X-Replaced-Path` and `X-Client-Certificate` (empty for browsers). A direct
  client can send all of them.
- **Other sessions reach the pod IP.** The ingress connects from a Traefik pod
  IP in the same pod range (10.224.0.0/16) as every session. A second session
  of the same user reached the first one's `:5000` directly.

## The model

Every request and WebSocket upgrade to `:5000` that does not come from
loopback must carry the **session owner's CANFAR login**:

1. The CANFAR login sets the `CADC_SSO` cookie for `.canfar.net`, so the
   browser sends it to `workloads.canfar.net` on page loads, fetches and
   WebSockets.
2. The front asks CADC's whoami (`https://cadc-west-01.canfar.net/ac/whoami`,
   override with `CANFAR_WHOAMI_URL`) with that cookie and does not follow the
   redirect. Only a 302 to `/ac/users/<owner>` lets the request through. Any
   other answer gets 401, a page saying "Log in to CANFAR, then reload" with a
   link to the Science Portal. If whoami can't be reached or answers 5xx, the
   front sends 503 (fail closed).
3. The **owner** is `skaha_username`, which Skaha's contributed launch
   template sets (`helm/skaha-config/launch-contributed.yaml` in
   opencadc/science-platform), or else the `/arc/home/<user>` HOME the same
   template sets. If neither is present, every remote request gets 503 and the
   front logs `owner gate: session owner unknown`.
4. Verdicts are cached by the SHA-256 of the cookie: 5 minutes when allowed,
   30 s when refused. whoami failures are never cached. Cookie values are
   never logged, and `CADC_SSO` is removed from the requests forwarded to the
   tools.
5. **Loopback** (the session's own processes) bypasses the gate.
6. **`/_canfar/healthz`** answers `ok` without a cookie and reveals nothing.
   Skaha's liveness, readiness and startup probes are TCP checks on `:5000`,
   so they don't depend on it.

Behind the gate nothing changes: tools stay on loopback (`make
test-listeners`), Jupyter keeps its Origin and XSRF checks, and Studio's dsh
launch-token redirect works as before, but only for the owner.

Where the gate runs:
- `scripts/lib/canfar_owner_gate.py`, used by `studio-canfar-proxy.py`,
  `openscience-canfar-proxy.py` and `orx-canfar-proxy.py`;
- `scripts/canfar-owner-gate.mjs`, used by the ghostty-web server, which is the
  terminal image's front.

`ray-manager` has token auth of its own and no gate.

`CANFAR_OWNER_GATE=off` turns the gate off, for local tests only. Skaha does
not let users set environment variables on contributed sessions.

## Limits

- **A browser without a CANFAR login** (private window, another browser, a
  logged-out portal) gets the 401 page. Log in at the Science Portal in that
  browser, then reload.
- **`canfar lab open` from a laptop** opens the session URL in the laptop's
  default browser. It only works if that browser is logged in to CANFAR.
- **Scripts and `curl`** need the owner's cookie value
  (`-b "CADC_SSO=<value>"`). A client certificate is not accepted, because
  the gate can't verify the `X-Client-Certificate` header. For the live
  `make test-canfar-session` tab checks, set `CANFAR_SSO_COOKIE`. Without it,
  that test only checks the gate (health 200, root 401).
- **Shared sessions:** only the owner gets in. Collaborators need their own
  sessions.
- **The cookie is the user's whole CANFAR login.** Anyone holding it can act
  as the user everywhere on CANFAR. The gate only reads it, sends it only to
  CADC's whoami, and strips it before the tools. Pages served by the tools
  run on the same origin, though, so they could still read it if it isn't
  `HttpOnly`.
- **whoami is a dependency.** A CADC outage refuses new logins (503). Owners
  verified in the last 5 minutes stay in.

## Tests

- `make test-host` runs the gate logic in Python and in Node against a stub
  whoami.
- `make test-local` runs `scripts/test-owner-gate-local.sh` for studio,
  terminal, openscience and openresearch. It checks:
  - 401 with no cookie and with another user's cookie;
  - the owner's cookie gets through, over HTTP and WebSocket;
  - loopback bypasses the gate;
  - the health path answers;
  - 503 when whoami is down;
  - no cookie value appears in the session log.
