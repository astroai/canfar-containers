# Distributed Ray on AstroAI (CANFAR)

User-owned Ray clusters: a **contributed `ray-manager`** session launches
**headless `ray-worker`** sessions over pod networking. Images are published as
`images.canfar.net/astroai/ray-manager:<tag>` and
`images.canfar.net/astroai/ray-worker:<tag>`.

```mermaid
flowchart TB
  User[You] --> Portal["Science Portal / canfar create"]
  Portal --> Mgr["ray-manager :5000"]
  Mgr --> Pref[Network preflight]
  Pref --> W1[ray-worker]
  Pref --> W2[ray-worker]
  Mgr --> Dash["/dashboard/ → Ray Dashboard :8265"]
  Mgr --> Jobs["CANFAR_RAY_JOBS_ADDRESS → Jobs API"]
  Jobs --> Run["canfar lab run"]
```

## Prefer

| Path | Why |
|------|-----|
| AstroAI hub → **Start batch compute** | Autoscaling manager + OpenResearch wire |
| **`canfar lab cluster start`** | Same from a terminal (always autoscaling) |
| **`canfar lab run train.py`** | Runs a program on that cluster and waits |
| Ray Dashboard at `connectURL/dashboard/` | Watch jobs, nodes, logs. Not the submit command. |
| Manager control panel at `/` | Auth, network check, fallback create/stop |
| One `ray-worker` image | Request `gpus=N` per worker; CPU and GPU share the image |


The FastAPI control panel is feature-frozen for stability (`ray/manager/FROZEN.md`).
ML/CUDA stacks live in user pixi/uv projects. Spill/temp need **`/scratch`** on
every node. Persist cluster state under `/arc/home/<user>/` or
`/arc/projects/<group>/` — not the `/arc` mount root.

## Images

| Image | Skaha type | Portal | Parent |
|-------|------------|--------|--------|
| `ray-manager` | Contributed | Register — users launch this | Fat `base` (compilers + shell tools) |
| `ray-worker` | Headless | Manager launches workers | Slim `ray-base` (python bake stage) |
| `ray-worker-improc` | Headless | Pools with `image=ray-worker-improc` | `improc` + Ray in the science venv |
| `ray-base` | Build-only | — | Minimal apt + `canfar-lab` + Ray |

Workers join with the image Ray venv. Env snapshots stay on `/arc`
(`canfar lab save` / `resume` in an interactive session). `/scratch` is
**per-pod** — not shared with the manager or other sessions; put shared data
on `/arc`.

## Build and test

```bash
TAG=$(date -u +%y.%m)
make build-ray BUILD_TAG=$TAG TAG=$TAG
make test-ray
make push-ray TAG=$TAG BUILD_TAG=$TAG
make test-canfar-ray TAG=$TAG
make test-canfar-ray-gpu TAG=$TAG
```

Ray layers use the **same bake `TAG` as `base`**.

**Cluster ABI (Ray best practice):** `ray-manager` and `ray-worker` share
`PYTHON_VERSION` (default `3.13`) and the exact pin in `config/ray-deps.txt`
(`ray[default]==…`). Bump that pin deliberately and rebuild both with
`make build-ray`. Floating Ray independently on each image would break joins.

The Ray venvs bound `canfar-lab` and `canfar` (`config/ray-lab.txt`) because
the head runs the autoscaler from canfar-lab. The build runs
`scripts/lib/ray-autoscaler-smoke.py` (provider import, Ray schema check of
the generated YAML, one stubbed scale-up). An unreleased canfar-lab:
`make build-ray CANFAR_LAB_DIST=/path/to/canfar-lab/dist`.

For Jobs / Dashboard on CANFAR, start the manager with **≥8 GiB** memory.

If headless probes hang Pending, see
[OPERATORS.md — platform notes](OPERATORS.md#platform-notes-headless-pending)
or set `CANFAR_RAY_SKIP_PREFLIGHT=1` for UI-only checks.

## Authentication

Two separate things:

1. **CANFAR** — the manager launches workers with your CANFAR credentials:
   run `canfar login` once from any AstroAI session. Credentials live in
   `~/.canfar/config.yaml` (and `~/.ssl/cadcproxy.pem`) on `/arc/home`. The
   manager works on a private copy on its own `/scratch`
   (`CANFAR_LAB_PRIVATE_CONFIG_DIR`) and never rewrites the shared file, so
   it cannot change the server or credentials your other sessions use.
2. **Ray token** — every cluster runs with `RAY_AUTH_MODE=token`. The first
   manager creates `~/.ray/auth_token` (mode 0600, directory 0700). The head,
   the workers (which get only `RAY_AUTH_TOKEN_PATH`, never the value) and
   every client present it. Without it nobody on the pod network can submit
   jobs, run code on your workers, or reach the dashboard.

The manager API, UI actions and the `/dashboard/` proxy need the token as
`Authorization: Bearer <token>` or `X-Ray-Authorization: Bearer <token>`
(canfar-lab sends the second when `Authorization` carries a CANFAR token for
the Skaha proxy). The UI asks for it once and keeps an HttpOnly,
SameSite=Strict cookie. `/healthz` and `/readyz` stay open.
`RAY_MANAGER_API_SECRET` adds a second accepted secret;
`RAY_MANAGER_AUTH=off` disables the check (local tests only).

`canfar lab run`, `RayExecutor` and `canfar lab cluster status` read the
token from `~/.ray/auth_token` and keep the x509 / `CANFAR_TOKEN` hook for
the Skaha proxy. To rotate: stop the cluster, delete `~/.ray/auth_token`,
start again.

### Registry

Workers launch **public first**. Skaha refuses unlabelled Harbor tags; only
then does the provider retry `--private` with a credential from the canfar
config, and it remembers that image. The secret is never put in worker env.
Tests read it from `CANFAR_REGISTRY__*` or `~/.docker/config.json` at run
time and never write it to `/arc` (`CANFAR_TEST_PERSIST_REGISTRY=1` opts in
to the old bootstrap).

**Operators:** label every Ray image tag you publish so users need no
credential. In Harbor (`images.canfar.net`), open project `astroai`, the
repository (`ray-manager`, `ray-worker`, `ray-worker-improc`), select the
tag, **Add labels**, and add the platform label (`contributed` for
`ray-manager`, `headless` for the workers). Release tags get labelled by
`make release-push`; ad-hoc tags (`26.12-ray1`) stay unlabelled and need
`--private`.

## Network preflight

Preflight starts a headless probe and checks **worker→manager** TCP on Ray ports
(6379–6381). Manager→worker samples against the probe pod are not used (the probe
never listens on Ray ports).

| Outcome | Meaning |
|---------|---------|
| Probe stays **Pending** | Headless scheduling issue — [science-platform#1124](https://github.com/opencadc/science-platform/issues/1124) |
| `worker→manager` checks fail | Often **wrong Skaha server** in `~/.canfar` on `/arc/home/<user>` (e.g. manager on staging, `active.server=canfar` → workers on production). Also possible: true session-to-session network isolation |
| Worker log: cannot reach head `:6379` | Same class — confirm worker and manager are on the same server (`canfar auth show` / session lists) before assuming platform isolation |

**Server pin:** `/arc/home/<user>/.canfar` must use the same `active.server` as the cluster where the manager runs. Registry bootstrap can set `ACTIVE_SERVER=staging` (or `canfar`). Manager sessions also accept `CANFAR_ACTIVE_SERVER` / `ACTIVE_SERVER` env to re-pin on startup.

Preflight results are bound to the manager pod IP. Creating a cluster after moving
to a new manager session requires a fresh preflight.

## Web UI

Contributed **`ray-manager`** serves port **5000** under
`/session/contrib/<session-id>/` (prefix stripped before the container).

| Surface | Purpose |
|---------|---------|
| `/` | Auth, preflight, create/stop cluster, worker table |
| `/dashboard/` | Official Ray Dashboard (proxy to `127.0.0.1:8265`) |
| `/actions/*` | Form POSTs for cluster lifecycle |
| `/api/v1/*` | JSON automation |

Always open the Dashboard **with a trailing slash**, using the session connect
URL (`…/dashboard/`), not a bare workloads hostname.

On the manager pod, Jobs clients use **`CANFAR_RAY_JOBS_ADDRESS`**
(`http://127.0.0.1:8265`).

### OpenResearch (`orx`) on Ray

AstroAI’s `openresearch` image defaults compute to CANFAR batch (Ray Jobs under
the hood). Preferred path:

```bash
# From openresearch (or any AstroAI session with canfar auth):
# AstroAI hub → Start batch compute
# Then in OpenResearch: run experiments (no --backend needed)
```

A cluster started later from the session (`canfar lab cluster start`, or an
agent's `cluster_start` MCP tool) is picked up too: startup keeps
`orx-wire-compute.py --watch` running, which copies the persisted manager
connect URL into OpenResearch's `~/.config/openresearch/ray.json`.

Manual (override discovery). orx reads `ray.json`, then
`ASTROAI_RAY_JOBS_ADDRESS`, then `RAY_DASHBOARD_URL` (not
`CANFAR_RAY_JOBS_ADDRESS`):

```bash
export ASTROAI_RAY_JOBS_ADDRESS=http://127.0.0.1:8265   # on the manager
# or <connectURL>dashboard from another session
orx exp run <expId> --backend ray
```

Every session image (base and everything built on it) ships the Ray Jobs client (same pin as the
cluster) in `/opt/canfar`, so the agent's `job_*` MCP tools and `canfar lab
run|jobs` work from any session. Clusters they start use
`ray-manager`/`ray-worker` at the session image's tag (`RAY_IMAGE_TAG`, baked
at build; a `local` build falls back to `latest`).

CANFAR session create/join stays in the AstroAI hub (`/astroai-agents/`) or
ray-manager — not in upstream OpenResearch’s Compute list.

Local UI smoke: `./scripts/test-ray-ui-local.sh` (part of `make test-ray`).

## Cluster workflow

Usual path: autoscaling. One click or one command, then a job with `--cpus`.

```bash
# AstroAI hub → Start batch compute
# or:
canfar lab cluster start
canfar lab run train.py --cpus 2   # discovers the Running manager automatically
```

`cluster start` writes the per-user cluster config (below) and creates the
manager if needed. Ray adds `ray-as-*` workers when a job needs resources
and removes them when idle. Pool changes apply to a running manager;
changing the manager itself (mode, image, autoscaler version) replaces it,
and `cluster start` refuses to replace a manager with running jobs unless
you pass `--force`.

The manager UI still exists for auth, the network check, and fallback
create/stop. Sequence when using the UI:

```mermaid
sequenceDiagram
  participant U as User
  participant M as ray-manager
  participant C as canfar / Skaha
  participant W as ray-workers
  U->>M: Run network preflight
  M->>C: Headless probe
  U->>M: Create cluster N workers
  M->>C: Launch ray-worker sessions
  C->>W: Start workers
  W->>M: Join Ray head
  U->>M: Open /dashboard/ or run jobs from CLI
  U->>M: Stop cluster
  M->>C: Delete workers
```

1. **Run network preflight**
2. **Create cluster** — worker count, CPU/RAM, GPUs per worker, `min_joined`, partial-start policy
3. **Use Ray** — Dashboard, `ray.init(address="auto")`, or `canfar lab run train.py --cpus 2 --memory 8GiB`
4. **Stop cluster** — destroys worker sessions

Partial-start policies: `accept_partial`, `fail_and_cleanup`, `continue_waiting`.

State lives at `~/.astroai/ray/clusters/<cluster-id>/state.json` (worker logs archived
beside it). Each manager session defaults `RAY_CLUSTER_ID` to `mgr-<skaha_sessionid>`
so a new manager does not inherit another pod’s `default` state on shared `/arc/home`.
Override `RAY_CLUSTER_ID` for a stable team path under `/arc/projects` if needed.
On manager start, terminal-phase leftovers are destroyed (startup GC); **Reconcile
state** refreshes membership for an active cluster after restart.

## Autoscaling (Ray-native, on demand)

**One Ray cluster per user.** Your workloads share it through typed **node
pools**; never share a cluster across users (one token, one set of
credentials, one `/arc/home`).

The head starts with `ray start --head --autoscaling-config=<yaml>`. Ray's
autoscaler (v1 by default; `--autoscaler-version 2` opts in to v2) drives a
CANFAR node provider from canfar-lab (`canfar_workload.autoscaler`). Each
update it lists Skaha once, launches `ray-as-<cluster>-<pool>-*` headless
sessions with `replicas=N`, and deletes idle or failed ones.

### Cluster config on /arc

```
~/.canfar/lab/ray/
  active                         name of your cluster (one per user)
  clusters/<name>/
    cluster.json                 pools + manager settings (canfar lab cluster start)
    autoscaling.yaml             generated for Ray (re-read every update)
    autoscaler-status.json       provider status: pools, Pending ages, errors
    head.json                    head pod IP and ports (headless clients)
    nodes/<session>.json         worker IPs (Skaha does not report pod IPs)
    manager-heartbeat            workers exit when it goes stale
```

Skaha rejects `-e` on contributed sessions, so the manager reads this
directory (`canfar-lab autoscaler manager-env`). An old
`~/.config/canfar/lab/ray-manager.env` is converted once.

### Node pools

| Pool | Shape | Max | Use |
|------|-------|-----|-----|
| `cpu` | flexible 2c/8G | 8 | default |
| `cpu-io` | flexible 4c/16G, 4 Pending | 8 | download-heavy fan-out |
| `mem-xl` | fixed 8c/64G, then flexible | 2 | big-memory reduce steps |
| `gpu` | fixed 4c/16G + 1 GPU | 1 | GPU tasks (no flexible fallback) |

```bash
canfar lab cluster start --pool cpu-io:image=ray-worker-improc --pool mem-xl
canfar lab cluster pools          # pools, shapes and their Ray resource names
canfar lab cluster status         # per-pool running/starting/pending, errors
```

Each worker advertises `pool_<name>` (dashes become underscores) and the
label `astroai.pool=<name>`. Pin work to a pool:

```python
@ray.remote(num_cpus=4, resources={"pool_cpu_io": 1})
def fetch(exposure): ...

@ray.remote(num_cpus=8, memory=40 * 2**30, resources={"pool_mem_xl": 1})
def assemble(tile): ...
```

**Flexible first.** CANFAR RAM is close to fully allocated: a fixed request
can stay Pending for hours while a flexible pod starts in under a minute.
A fixed pool's launch that stays Pending past `pending_minutes` is deleted
and the next launch uses its fallback shape. Launch failures back off
(20 s doubling to 10 min) and Skaha's error text shows in
`cluster status`, the status JSON and the UI.

**Memory.** Workers pass `--memory` and `--object-store-memory` (65% / 20%
of the pool's RAM), capped by the pod's cgroup limit, so a flexible pod does
not advertise the node's whole RAM.

**Images.** `ray-worker` (slim) or `ray-worker-improc` (Ray inside the
improc science venv: astropy, photutils, torch, sourcextractor++). For a
pixi environment on `/arc`, point tasks at its interpreter:

```python
ray.init(runtime_env={"py_executable": "/arc/projects/<group>/envs/cfhtcast/.pixi/envs/default/bin/python"})
```

The environment needs the same Python minor and `ray[default]==<pin>`.

### Two workloads on one cluster (cfhtcast + pensus)

```bash
canfar lab cluster start \
  --pool cpu-io:image=ray-worker-improc,max=8 \
  --pool mem-xl:max=2
canfar lab run cfhtcast_fetch.py --cpus 0   # driver on the head, tasks pin pool_cpu_io
canfar lab run pensus_assemble.py --cpus 0  # tasks pin pool_mem_xl
```

`max_workers` per pool is the quota between the two: cfhtcast's downloads
cannot take pensus's big-memory nodes, and each pool scales to zero when its
workload is idle. For many independent shell jobs without Ray, see
`canfar lab fanout`.

### Headless manager

`canfar lab cluster start --mode headless` runs the manager as a headless
session (no interactive-session slot). It writes `head.json`; clients in
your other sessions use `http://<head pod IP>:8265` with the token. There is
no Skaha URL, so the browser dashboard is only reachable from a session on
the platform.

### Limits

- **Head restarts are fatal to running work.** Workers keep running for
  `gcs_rpc_server_reconnect_timeout_s` (Ray default 60 s;
  `--gcs-reconnect-timeout` raises it) and exit when the head does not come
  back. Ray has no GCS fault tolerance without external Redis.
- Idle workers stop after `idle_timeout_minutes` (default 5).
- The manager deletes finished `ray-as-*` sessions of its cluster every
  5 minutes and on start.

Verify end-to-end on CANFAR (join, a task on 2 nodes, idle scale-down):

```bash
make test-canfar-ray-autoscale TAG=$(date -u +%y.%m)
```

## Manager API

All routes except `/healthz`, `/readyz` and `/login` need the Ray token.

| Endpoint | Purpose |
|----------|---------|
| `GET /api/v1/auth/status` | Credential check |
| `POST /api/v1/preflight/run` | Network preflight (`?async=1`) |
| `POST /api/v1/cluster/create` | Launch workers (`?async=1`) |
| `POST /api/v1/cluster/stop` | Stop and destroy workers |
| `POST /api/v1/cluster/reconcile` | Refresh state |
| `POST /api/v1/cluster/clean-orphans` | Destroy untracked workers |
| `POST /api/v1/workers/{id}/retry` | Retry a failed worker |
| `GET /api/v1/status` | Full cluster JSON, with an `autoscaler` block per pool |
| `GET /api/v1/workers/{id}/logs` | Archived worker logs |

## Layout

```
ray/manager/                 FastAPI + cluster lifecycle
ray/worker/                  Worker entrypoint helpers
scripts/test-ray-*.sh        Local and CANFAR tests
examples/ray/                Container smokes
```

## Related

- [USAGE.md](USAGE.md) — general sessions
- [OPERATORS.md](OPERATORS.md) — publish and platform notes
- [astroai-lab](https://github.com/astroai/canfar-lab) — `canfar lab cluster start` + `run` (not `ray job submit`)
- Starter notebook in-image: `/opt/astroai/notebooks/ray_train.ipynb`
