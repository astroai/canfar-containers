# Distributed Ray on AstroAI (CANFAR)

Each user gets one autoscaling Ray cluster. A **`ray-manager`** session runs
the Ray head and Ray's autoscaler; the autoscaler launches **`ray-worker`**
headless sessions (`ray-as-<cluster>-<pool>-*`) when jobs need them and
deletes them when idle. By default the manager is itself a **headless**
session: it uses no interactive-session slot, and your other sessions reach
it on its pod IP with the cluster's Ray token.

```mermaid
flowchart LR
  Start["AstroAI hub: Start batch compute<br/>or canfar lab cluster start"] --> Mgr["ray-manager (headless)<br/>head :6379, dashboard + Jobs API :8265"]
  Mgr -- "Ray autoscaler" --> W["ray-as-* worker sessions<br/>(ray-worker, improc, specproc)"]
  Mgr -- "head.json, heartbeat" --> Arc[("/arc/home/&lt;user&gt;/.canfar/lab/ray")]
  Arc --> Studio["CANFAR Studio /ray/<br/>(dashboard, token added)"]
  Arc --> Run["canfar lab run, RayExecutor"]
  Arc --> Orx["OpenResearch (orx)<br/>via 127.0.0.1:8266 relay"]
```

## Use it

```bash
canfar lab cluster start             # or: AstroAI hub -> Start batch compute
canfar lab run train.py --cpus 2     # runs on the cluster and waits
canfar lab cluster status            # pools, workers, errors, dashboard URL
canfar lab cluster stop
```

`cluster start` writes your cluster config, starts the manager if none is
running and waits until it answers. Run it again with other pools to change
the live cluster. Changing the manager itself (mode, image, autoscaler
version) replaces it; `cluster start` refuses that while jobs are running
unless you pass `--force`.

**Dashboard.** In a **CANFAR Studio** session open `<studio URL>/ray/`.
Studio's proxy finds your head (below), adds the Ray token server-side and
proxies the dashboard (pages, API, websockets). It says so when no cluster
is running. `/ray/` is read-only for the browser: requests that change
something (submit or stop a job) need the token in an `X-Ray-Authorization`
header. From a terminal on the platform, the dashboard is also at
`http://<head pod IP>:8265` with the token.

**OpenResearch.** The **AstroAI hub** (`/astroai-agents/` in the
`openresearch` and `openscience` images) wires `orx` to the cluster when you
click **Start batch compute**, and `orx-wire-compute.py --watch` picks up a
cluster started later. orx sends no Ray token, so its `ray.json` points at a
relay on `127.0.0.1:8266` (`ASTROAI_RAY_RELAY_PORT`) that adds the token
and forwards to the current head. Ray SDK clients get the real address in
`CANFAR_RAY_JOBS_ADDRESS`.

Every session image built on `base` ships Ray (same pin as the cluster) and
canfar-lab in `/opt/canfar`, so `canfar lab run|jobs` and the agent's
`cluster_*` / `job_*` MCP tools work from any session. Clusters use
`ray-manager` / `ray-worker` at the session image's tag (`RAY_IMAGE_TAG`;
a `local` build falls back to `latest`).

### Where clients find the head

```
~/.canfar/lab/ray/
  active                         name of your cluster (one per user)
  clusters/<name>/
    cluster.json                 pools + manager settings (canfar lab cluster start)
    head.json                    {"ip", "dashboard_port", "mode", "session_id", ...}
    manager-heartbeat            touched every 5 s by the manager
    autoscaling.yaml             generated for Ray (re-read every update)
    autoscaler-status.json       per pool: running, Pending ages, last error
    nodes/<session>.json         worker IPs (Skaha does not report pod IPs)
~/.ray/auth_token                the Ray token (0600)
```

canfar-lab, Studio's `/ray/` and the orx relay read `active` and
`head.json`; the last two treat a manager whose heartbeat is older than
120 s (`RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS`) as gone. Skaha rejects `-e` on
contributed sessions, so a manager reads its settings from this directory
(`canfar-lab autoscaler manager-env`).

## Node pools

**One cluster per user**, shared by your workloads through typed pools.
Never share a cluster across users (one token, one set of credentials, one
`/arc/home`).

| Pool | Shape | Max | Use |
|------|-------|-----|-----|
| `cpu` | flexible 2c/8G | 8 | default |
| `cpu-io` | flexible 4c/16G, 4 Pending | 8 | download-heavy fan-out |
| `mem-xl` | fixed 8c/64G, then flexible | 2 | big-memory reduce steps |
| `gpu` | fixed 4c/16G + 1 GPU | 1 | GPU tasks (no flexible fallback) |

```bash
canfar lab cluster start --pool cpu-io:image=improc,max=8 --pool mem-xl:max=2
canfar lab cluster pools          # pools, shapes and their Ray resource names
```

Each worker advertises the resource `pool_<name>` (dashes become
underscores) and the label `astroai.pool=<name>`. Pin work to a pool:

```python
@ray.remote(num_cpus=4, resources={"pool_cpu_io": 1})
def fetch(exposure): ...
```

`max_workers` per pool is the quota between workloads, and each pool scales
to zero on its own. For many independent shell jobs without Ray, see
`canfar lab fanout`.

- **Flexible first.** CANFAR RAM is close to fully allocated: a fixed request
  can stay Pending for hours while a flexible pod starts in under a minute.
  A fixed launch Pending past `pending_minutes` is deleted and the next one
  uses the fallback shape. Launch failures back off (20 s doubling to
  10 min); Skaha's error text shows in `cluster status`.
- **Memory.** Workers advertise 65% (heap) and 20% (object store) of the
  pool's RAM, capped by the pod's cgroup limit.
- **Images.** `ray-worker`, or a science image: `improc` (Ray inside the
  improc venv: astropy, photutils, torch, torchfits, xmatcher,
  sourcextractor++) or `specproc` (Ray inside the specproc venv: Payne Zero,
  torch, torchfits, xmatcher, torchgaiaxp). A science pool launches its
  workers with `cmd=/opt/astroai/bin/start-ray-worker.sh`. For a pixi
  environment on `/arc`, use
  `ray.init(runtime_env={"py_executable": "/arc/projects/<group>/envs/<env>/.pixi/envs/default/bin/python"})`;
  it needs the same Python minor and `ray[default]==<pin>`.
- **Storage.** `/scratch` is per pod (Ray's temp and spill); put shared data
  on `/arc/home/<user>/` or `/arc/projects/<group>/`, not the `/arc` root.

### Limits

- **A head restart ends running work.** Ray has no GCS fault tolerance
  without external Redis. Workers wait `--gcs-reconnect-timeout` (default
  60 s), then exit.
- **Workers exit when the manager is gone.** Each worker checks
  `manager-heartbeat` every 10 s; when it is missing or older than its
  timeout the worker stops Ray and exits (code 3), so it does not hold a
  session.
- Idle workers stop after `idle_timeout_minutes` (default 5). The manager
  deletes finished `ray-as-*` sessions every 5 minutes and on start.

## Authentication

1. **CANFAR.** The manager launches workers with your CANFAR credentials:
   run `canfar login` once from any AstroAI session (stored in
   `~/.canfar/config.yaml` on `/arc/home`). The manager works on a private
   copy on its own `/scratch` and never rewrites the shared file.
2. **Ray token.** Every cluster runs with `RAY_AUTH_MODE=token`. The first
   manager creates `~/.ray/auth_token`. The head, the workers (which get only
   `RAY_AUTH_TOKEN_PATH`, never the value) and every client present it as
   `Authorization: Bearer <token>`. Without it nobody on the pod network can
   submit jobs, run code on your workers or read the dashboard. To rotate:
   stop the cluster, delete the file, start again.

## Contributed manager (opt-in)

`canfar lab cluster start --mode contributed` runs the manager as a
contributed session instead: it takes an interactive slot and gets a Skaha
URL, `…/session/contrib/<id>/`, with the manager web UI at `/` and the
dashboard at `/dashboard/` (its port 8265 stays on 127.0.0.1). Studio's
`/ray/` links there.

| Surface | Purpose |
|---------|---------|
| `/` | Sign in with the token, network check, cluster and worker table |
| `/dashboard/` | Ray Dashboard (proxy to `127.0.0.1:8265`; open it with the trailing slash) |
| `/api/v1/*` | JSON API (below) |
| `/healthz`, `/readyz`, `/login` | Open |

Every contributed session of every user shares one origin
(`workloads.canfar.net`), so the manager is hardened against other pages on
that origin:

- Reads accept the token as `Authorization` / `X-Ray-Authorization` or the
  sign-in cookie (HttpOnly, SameSite=Strict). **Changes** (`POST`, `PUT`,
  `PATCH`, `DELETE`, including the proxied dashboard) refuse the cookie
  alone (403) and need the token in a header. The UI keeps the token in page
  memory only (never in storage or a readable cookie), asks for it once per
  page (**Unlock**) and sends it as `X-Ray-Authorization`.
- Every response, including the proxied dashboard, carries
  `Content-Security-Policy: frame-ancestors 'none'` and
  `X-Frame-Options: DENY`, and Ray's own token cookie never reaches the
  browser.

**Residual risk.** A page from another contributed session on the same
origin can still *read* what your signed-in browser can GET (status, logs,
the dashboard) with your cookie, and a window it opens is same-origin and
scriptable. It cannot change anything without the token. Prefer the
headless default; sign out of a contributed manager when you are done.

`canfar-lab` sends the token as `X-Ray-Authorization` when `Authorization`
carries a CANFAR token for the Skaha proxy. `RAY_MANAGER_API_SECRET` adds a
second accepted secret; `RAY_MANAGER_AUTH=off` disables the check (local
tests only). The control panel is feature-frozen (`ray/manager/FROZEN.md`).

| Endpoint | Purpose |
|----------|---------|
| `GET /api/v1/status` | Cluster JSON, with an `autoscaler` block per pool |
| `GET /api/v1/auth/status` | CANFAR credential check |
| `POST /api/v1/auth/check` | Token check (header only) |
| `POST /api/v1/preflight/run` | Network preflight (`?async=1`) |
| `POST /api/v1/cluster/create` | Fixed workers (`?async=1`) |
| `POST /api/v1/cluster/stop` | Stop and destroy workers |
| `POST /api/v1/cluster/reconcile` | Refresh state |
| `POST /api/v1/cluster/clean-orphans` | Destroy untracked workers |
| `POST /api/v1/workers/{id}/retry` | Retry a failed worker |
| `GET /api/v1/workers/{id}/logs` | Archived worker logs |

### Fallback: a fixed number of workers

Without autoscaling, the contributed UI (or `POST /api/v1/cluster/create`)
launches N `ray-worker` sessions: run the **network preflight**, **Create
cluster** (count, CPU/RAM, GPUs per worker, `min_joined`, partial policy
`accept_partial` / `fail_and_cleanup` / `continue_waiting`), use Ray, then
**Stop cluster**. Preflight starts a headless probe and checks worker→manager
TCP on 6379–6381. A probe stuck **Pending** is a Skaha scheduling issue
([science-platform#1124](https://github.com/opencadc/science-platform/issues/1124));
failing checks usually mean `~/.canfar` on `/arc/home` points at another
Skaha server than the manager's (`active.server`).

## Images

| Image | Parent | Harbor labels | Notes |
|-------|--------|---------------|-------|
| `ray-manager` | `base` | `headless`, `contributed` | Head + autoscaler + FastAPI manager; register it as Contributed for the opt-in mode |
| `ray-worker` | `base` | `headless` | `base` plus ~210 kB of worker scripts |
| `improc` | `base` | `headless` | Science image and Ray worker: Ray in the improc venv |
| `specproc` | `base` | `headless` | Science image and Ray worker: Ray in the specproc venv |

Skaha refuses unlabelled Harbor tags for public launches. **Label every Ray
tag you publish** (Harbor, project `astroai`, the repository, the tag, **Add
labels**); `make release-push` does not set labels. Unlabelled ad-hoc tags
(`26.12-ray1`) work only with `--private` and a registry credential: the
autoscaler tries a public launch first, then retries `--private` with the
credential from the canfar config (never put in worker env).

One venv runs Ray: `ASTROAI_RAY_VENV` (`/opt/canfar` from `base` in
`ray-worker` and `ray-manager`, with `ray`, `python` and `canfar-lab` in its
`bin/`; `/opt/astroai/venv/improc` or `/opt/astroai/venv/specproc` in the
science images, with `ray` and `python`).

**Science images as workers.** `improc` and `specproc` carry Ray at the
`config/ray-deps.txt` pin in their science venv (the image's default
`python`, on the shared `PYTHON_VERSION`) plus the worker scripts at the
`ray-worker` paths: `/opt/astroai/bin/start-ray-worker.sh`,
`/opt/astroai/bin/ray-network-probe.sh`, `/opt/astroai/lib/ray-version.sh`.
Their entrypoint is unchanged, so a batch job or a Studio session starts as
before; a worker gets the explicit command
`/opt/astroai/bin/start-ray-worker.sh` and the same env contract as
`ray-worker`. Ray only adds packages to those venvs: the build fails if it
would change torch, numpy, scipy or another protected package
(`RAY_VENV_PROTECT` in `scripts/lib/install-ray-venv.sh`). `improc-studio`
and `specproc-studio` inherit it: notebooks on the science kernel get the
Ray Jobs client at the cluster's version, and `ray` on the shell's PATH is
the science venv's (same pin), while `canfar lab` keeps its own Ray in
`/opt/canfar` and Studio's `/ray/` proxy needs no Ray at all. The retired `ray-worker-improc` image is not built
any more. Workers run as a headless session does: the user's uid (no passwd
entry needed), `/scratch` for Ray's temp, `TMPDIR` falling back to `/tmp`
when unusable, and no login profile.

**Cluster ABI.** Manager and workers share `PYTHON_VERSION` and the exact
`ray[default]==…` pin in `config/ray-deps.txt`; bump it deliberately and
rebuild all Ray images together. `config/ray-lab.txt` bounds `canfar-lab`
and `canfar`, because the head runs the autoscaler from canfar-lab.

## Build and test

```bash
TAG=$(date -u +%y.%m)
make build-ray BUILD_TAG=$TAG TAG=$TAG
make build-ray CANFAR_LAB_DIST=../canfar-lab/dist    # unreleased canfar-lab wheel (base too)
make test-ray                      # containers, local cluster, UI, scenarios, lab loop
make test-ray SMOKE=1              # fast subset
make test-ray-science              # improc + specproc workers on a local head (build them first)
make release-push-ray TAG=$TAG
make test-canfar-ray TAG=$TAG             # live: headless start, pod IP + token, /ray/, a 1-node job
make test-canfar-ray-autoscale TAG=$TAG   # live: 2-node job, idle scale-down to zero
make test-canfar-ray-contributed TAG=$TAG # live: contributed UI/API, fixed workers
make test-canfar-ray-gpu TAG=$TAG
```

The build checks each Ray image: `canfar-lab` within `config/ray-lab.txt`,
Ray equal to the stamp, `scripts/lib/ray-autoscaler-smoke.py` (provider
import, Ray's schema check of the generated YAML, one stubbed scale-up) and
`canfar-lab cluster --help`. `scripts/test-ray-scenarios-local.sh` runs a
headless head in Docker and covers token refusal, pool labels, worker
replacement, the manager's auth matrix and framing headers, Studio's `/ray/`,
the orx relay, a worker exiting on a stale heartbeat and a head restart.

The live tests delete only what they created, never stop a manager given by
`RAY_MANAGER_URL`, and refuse to start a headless cluster while you already
have one. Start the manager with **≥8 GiB** for Jobs and the dashboard.

## Layout

```
ray/manager/                       FastAPI manager (contributed UI, API, dashboard proxy)
ray/worker/start-worker.sh         Worker entrypoint (labels, memory caps, heartbeat watchdog)
scripts/startup-ray-manager.sh     Manager boot: token, head.json, heartbeat, head start
scripts/lib/ray_head.py            head.json + token lookup (Studio /ray/, orx relay)
scripts/lib/studio-canfar-proxy.py Studio, including /ray/
scripts/lib/orx-wire-compute.py    OpenResearch wiring and the Jobs relay
scripts/test-ray-*.sh              Local tests; scripts/test-canfar-ray.sh live
```

## Related

- [USAGE.md](USAGE.md) — general sessions
- [OPERATORS.md](OPERATORS.md) — publish and platform notes
- [canfar-lab](https://github.com/astroai/canfar-lab) — `canfar lab cluster` and `canfar lab run`
