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
loopback must prove it comes from the **session owner**:

1. **The gate's login form.** Without a valid login, the front answers 401
   with a small "Log in to CANFAR" form (username pre-filled with the owner).
   It posts to `<session>/_canfar/login`; the front sends the username and
   password to CADC's login service (`https://cadc-west-01.canfar.net/ac/login`,
   override with `CANFAR_LOGIN_URL`) and checks the token it returns with
   whoami (`Authorization: Bearer`). If whoami names the owner, the front
   keeps a random key (in memory, as a SHA-256) and sets the `canfar_gate`
   cookie: `HttpOnly`, `SameSite=Lax`, `Secure` behind HTTPS, `Path=/session/contrib/<id>`,
   7 days. The CADC token and the password are dropped right away.
   `<session>/_canfar/logout` forgets the key and clears the cookie.
   - The form only accepts the owner's username. Other names never reach
     CADC, so the form can't be used to test other people's passwords.
   - Five refused passwords in 5 minutes lock the form for the rest of
     that window.
   - A post whose `Origin` is another site is refused.
   - After login the browser goes back to the page it asked for, but only
     within this session's path.
2. **A `CADC_SSO` cookie**, when the browser has one for `.canfar.net`, also
   works: the front asks CADC's whoami (`https://cadc-west-01.canfar.net/ac/whoami`,
   override with `CANFAR_WHOAMI_URL`) with it and does not follow the
   redirect. Only a 302 to `/ac/users/<owner>` lets the request through.
   Verdicts are cached by the SHA-256 of the cookie: 5 minutes when allowed,
   30 s when refused. If the browser sends several `CADC_SSO` cookies, any one
   that names the owner is enough. The Science Portal at www.canfar.net does
   not currently leave this cookie in the browser (it keeps its CADC token in
   browser storage), so most people use the form.
3. If whoami or the login service can't be reached or answers 5xx, the front
   sends 503 (fail closed). whoami failures are never cached.
4. The **owner** is `skaha_username`, which Skaha's contributed launch
   template sets (`helm/skaha-config/launch-contributed.yaml` in
   opencadc/science-platform), or else the `/arc/home/<user>` HOME the same
   template sets. If neither is present, every remote request gets 503 and the
   front logs `owner gate: session owner unknown`.
5. Cookie values, passwords and tokens are never logged. `CADC_SSO` and
   `canfar_gate` are removed from the requests forwarded to the tools.
6. **Loopback** (the session's own processes) bypasses the gate.
7. **`/_canfar/healthz`** answers `ok` without a cookie and reveals nothing.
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

- **Each browser logs in once per session** (and again after 7 days, or when
  the session's front restarts, since the keys live in memory).
- **The password is typed into a page served by the session.** The page is
  the image's own code and sends the password only to CADC's login service.
  But every contributed session is served from the same host
  (`workloads.canfar.net`), so check the address bar: it must be your own
  session's URL.
- **One origin for every session.** Skaha serves all contributed sessions from
  `workloads.canfar.net`, so a page in another user's session runs on the same
  origin as yours. The `Path`-scoped, `HttpOnly` cookie keeps the login out of
  other sessions' requests and scripts' `document.cookie`, but a malicious
  page opened while you are logged in to your session could still make
  requests to it. Only open sessions you trust. Per-session hostnames on
  Skaha's side would close this.
- **`canfar lab open` from a laptop** opens the session URL in the laptop's
  default browser, which shows the form the first time.
- **Scripts and `curl`** can post the form (`/_canfar/login`) and keep the
  `canfar_gate` cookie, or send a `CADC_SSO` cookie value
  (`-b "CADC_SSO=<value>"`). A client certificate is not accepted, because the
  gate can't verify the `X-Client-Certificate` header. For the live
  `make test-canfar-session` tab checks, set `CANFAR_SSO_COOKIE`. Without it,
  that test only checks the gate (health 200, root 401).
- **Shared sessions:** only the owner gets in. Collaborators need their own
  sessions.
- **Anyone with the session URL can lock the form** for 5 minutes by posting
  wrong passwords. A browser already logged in stays in.
- **CADC is a dependency.** A CADC outage refuses new logins (503). Browsers
  already logged in through the form stay in; `CADC_SSO` owners verified in
  the last 5 minutes stay in.

## Tests

- `make test-host` runs the gate logic in Python and in Node against a stub
  whoami and login service.
- `make test-local` runs `scripts/test-owner-gate-local.sh` for studio,
  terminal, openscience and openresearch. It checks:
  - the login form (401) with no cookie and with another user's cookie;
  - the form refuses a wrong password and another username;
  - the owner's password gives a session cookie that gets through, over HTTP
    and WebSocket, and a forged one doesn't;
  - the owner's `CADC_SSO` cookie gets through, over HTTP and WebSocket;
  - loopback bypasses the gate;
  - the health path answers;
  - 503 when whoami is down;
  - no cookie, password or token appears in the session log.
