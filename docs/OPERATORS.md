# Operators guide

For **AstroAI maintainers** who build, push, and register
`images.canfar.net/astroai/*` on the CANFAR Science Platform.

Skaha Helm charts and launch scripts live in
[opencadc/science-platform](https://github.com/opencadc/science-platform)
(platform team). This repo owns image build/push and Science Portal registration
inside the Harbor project **`astroai`**.

| Role | Scope |
|------|--------|
| **AstroAI maintainer** | Build, push, register, smoke-test images |
| **CANFAR platform admin** | Skaha Helm, ingress, launch ConfigMaps |

```mermaid
flowchart LR
  Build[make build-all / build-ray] --> Push[make push-* TAG=YY.MM]
  Push --> Harbor["images.canfar.net/astroai"]
  Harbor --> Portal[Science Portal registration]
  Portal --> Smoke[test-canfar-session / test-canfar / test-canfar-ray]
```

## Images and session types

| Image | Harbor path | Skaha type | Port | Portal? |
|-------|-------------|------------|------|---------|
| `base` | `…/astroai/base:<tag>` | — | — | No (parent / headless) |
| `improc` | `…/astroai/improc:<tag>` | Headless | — | Batch |
| `improc-studio` | `…/astroai/improc-studio:<tag>` | Contributed | 5000 | Yes |
| `specproc` | `…/astroai/specproc:<tag>` | Headless | — | Batch |
| `specproc-studio` | `…/astroai/specproc-studio:<tag>` | Contributed | 5000 | Yes |
| `openscience` | `…/astroai/openscience:<tag>` | Contributed | 5000 | Yes |
| `openresearch` | `…/astroai/openresearch:<tag>` | Contributed | 5000 | Yes |
| `studio` | `…/astroai/studio:<tag>` | Contributed | 5000 | Yes |
| `ray-manager` | `…/astroai/ray-manager:<tag>` | Headless (default) / Contributed | 5000 | Contributed mode only |
| `ray-worker` | `…/astroai/ray-worker:<tag>` | Headless | — | No — manager launches |
| `ray-worker-improc` | `…/astroai/ray-worker-improc:<tag>` | Headless | — | No — pool `image=ray-worker-improc`; not in `build-all` |
| `notebook` | `…/astroai/notebook:<tag>` | Notebook | 8888 | Not in `build-all` |
| `terminal` | `…/astroai/terminal:<tag>` | Contributed | 5000 | Yes |
| `improc-notebook` | `…/astroai/improc-notebook:<tag>` | Notebook | 8888 | Not in `build-all` |
| `improc-terminal` | `…/astroai/improc-terminal:<tag>` | Contributed | 5000 | Not in `build-all` |
| `specproc-notebook` | `…/astroai/specproc-notebook:<tag>` | Notebook | 8888 | Not in `build-all` |
| `specproc-terminal` | `…/astroai/specproc-terminal:<tag>` | Contributed | 5000 | Not in `build-all` |
| `marimo` | `…/astroai/marimo:<tag>` | Contributed | 5000 | Not in `build-all` |
| `vscode` | `…/astroai/vscode:<tag>` | Contributed | 5000 | Not in `build-all` |

OCI label `io.canfar.skaha.session.type` marks `headless` / `contributed` / `notebook`.

Ray: the manager runs headless by default; register **`ray-manager`** as Contributed only
for the opt-in contributed mode. Harbor labels: `ray-worker`, `ray-worker-improc` →
`headless`; `ray-manager` → `headless` + `contributed`. See [RAY.md](RAY.md#images).
Register **`improc-studio`** (Contributed, 5000). Leave **`improc`** headless for
batch. Build/push: `make build-improc` / `make push-improc`. `terminal` is in
`build-all`; `notebook`, `marimo`, `vscode` and the science terminal/notebook
variants stay outside it (Studio covers them; `make build-<name>`).
Legacy Harbor names `webterm` / `improc-webterm` were renamed to `terminal` /
`improc-terminal` — `scripts/harbor-cleanup.sh` still knows the old repos.

**`specproc` and `specproc-studio` are `astroai` catalog images.** The stack
vendors pPXF and MOOG. `make build-all` and `make push-all` include them.
Register `specproc-studio` (Contributed, 5000) and leave `specproc` headless.
Mount the shared line lists, grids, and filters readonly at `/specproc-data`
(see [USAGE](USAGE.md#spectroscopy-specproc)). The image does not contain them.

Users authenticate once with `canfar login` (credentials under `/arc/home`,
`~/.canfar/config.yaml`). Ray manager sessions reuse that home volume.

## Harbor (`astroai` public project)

Images: `images.canfar.net/astroai/<image>:<tag>`. Keep project **Public** so
anonymous pull works for portal users.

```bash
docker logout images.canfar.net 2>/dev/null || true
docker pull images.canfar.net/astroai/base:latest
```

Push still requires `docker login images.canfar.net`.

Build and publish:

```bash
# BUILD_TAG must match TAG so ray-manager bakes RAY_IMAGE_TAG for workers.
# TAG defaults to current UTC YY.MM when unset.
TAG=$(date -u +%y.%m)
make build-all BUILD_TAG="$TAG"
make push-all TAG="$TAG" BUILD_TAG="$TAG"
make build-ray BUILD_TAG="$TAG" TAG="$TAG"
make push-ray TAG="$TAG" BUILD_TAG="$TAG"
```

Each `push/<image>` (and `make push-latest-tags`) publishes `TAG` and **`latest`**
at the same digest. `make push-all` includes `base`. Prefer monthly **`YY.MM`**
tags in production docs.

Harbor GC (keeps this month, last month, and `latest` by default):

```bash
DRY_RUN=1 ./scripts/harbor-cleanup.sh   # preview
./scripts/harbor-cleanup.sh             # destructive
```

## Platform boundary

| Session type | Helm template | Container command | AstroAI `/skaha/startup.sh` |
|--------------|---------------|-------------------|-----------------------------|
| **Contributed** | `launch-contributed.yaml` | Image `CMD` | Yes |
| **Notebook** | `launch-notebook.yaml` | Platform `/skaha-system/start-jupyterlab.sh` by default | Only with platform override |
| **Headless** | `launch-headless.yaml` | User command / image `CMD` | Image-dependent |

Contributed ingress strips `/session/contrib/<session-id>` before the container.
Session UIs listen at `/` on port **5000**.

| Image | Proxy / listen notes |
|-------|----------------------|
| `terminal` | Listen `/` — relative `./client.mjs`, `./dist/*`, WebSocket under session path (ghostty-web) |
| `vscode` | `--server-base-path /session/contrib/<id>` for URL generation |
| `marimo` | Listen `/` — **no** `--base-url`; HTML proxy on :5000 sticks session name in tab |
| `notebook` | Ingress keeps path; Jupyter `base_url=session/notebook/<id>`; `appName` = session name |
| `openresearch` | Path-rewrite proxy on :5000 + HTML title stick; AstroAI pill (Terminal, hub, Compute); ghostty at `/astroai-terminal/` |
| `openscience` | Loopback proxy on :5000 (bearer token, loopback Host/Origin, base path via `/__astroai/boot.js`); AstroAI pill (hub, Compute) at `/astroai-agents/` |
| `studio`, `improc-studio`, `specproc-studio` | Tab-strip proxy (`studio-canfar-proxy.py`) on :5000: dsh Chat at `/`, Terminal, JupyterLab / marimo / VS Code (own base path, started on first open), Settings |
| `ray-manager` | Server-rendered HTML `<title>` = session name |

**Browser tab title:** Skaha sets the pod `hostname` to the session name (lowercase).
AstroAI images read it via `socket.gethostname()` (`scripts/lib/session_title.py`).

| Mechanism | Images |
|-----------|--------|
| `ASTROAI_TAB_TITLE` + stick script | `terminal`, `improc-terminal` |
| VS Code `window.title` | `vscode` |
| JupyterLab `page_config.json` `appName` | `notebook`, `improc-notebook` |
| `astroai-html-proxy.py` | `marimo` |
| `orx-canfar-proxy.py` / agent wizard / ghostty-web | `openresearch` |
| `studio-canfar-proxy.py` (`ASTROAI_TAB_TITLE`) | `studio`, `improc-studio`, `specproc-studio` |
| FastAPI HTML template | `ray-manager` |

Platform stock sessions (**CARTA**, **Firefly**, **desktop**) use third-party
images; tab titles are app-defined unless those images honor pod hostname.
Contributed AstroAI images above cover the interactive catalog operators register.

### Notebook override (platform request)

Stock notebook Jobs skip AstroAI `startup-notebook.sh`. To run the AstroAI
entrypoint, ask the science-platform team for a per-image override that sets
`command: ["/skaha/startup.sh"]` and passes the session id as `args` (port 8888).

## Science Portal checklist

1. Push `images.canfar.net/astroai/*:<tag>` (sessions + Ray + improc stack).
2. Register Contributed: `studio`, `improc-studio`, `specproc-studio`, `openscience`, `openresearch`, `ray-manager` → port **5000**.
3. Leave `base`, `improc`, `specproc`, and `ray-worker` headless. `python` is bake-only, never a Harbor image. Register `terminal` / `notebook` (and improc/specproc variants) as needed. `marimo` and `vscode` are not in `build-all`.
4. Document the published tag for users (`YY.MM`).
5. Smoke: `make test-canfar-session IMAGE=studio TAG=…`, `IMAGE=improc-studio`, `IMAGE=specproc-studio`, and `make test-canfar-ray TAG=…`.
6. **Agent verbs:** `make test-canfar-agents TAG=…` (lightweight in-session probe of the full agent verb surface — required after every image push; see below).

## Local smoke

```bash
make build-terminal
./scripts/test-local.sh terminal 5000
make build-notebook
./scripts/test-local.sh notebook 8888
```

## Post-push verification on CANFAR

Requires authenticated [`canfar`](https://opencadc.github.io/canfar/) (`canfar login`).

**Minimum after every image push:** create a real session, confirm Running +
healthy Connect URL, and **scan session logs for fatals** (no `FATAL:`,
tracebacks, OOM, or studio missing `dsh web token captured…`):

```bash
make test-canfar-session IMAGE=studio TAG=$(date -u +%y.%m)   # or terminal / openresearch / …
```

Local docker smokes are not a substitute — they miss Skaha Connect URL,
trusted-host, and path-prefix behaviour.

```mermaid
flowchart TD
  S1["make test-canfar-session IMAGE=…"] --> S2["Headless: make test-canfar IMAGE=base"]
  S2 --> S3["make test-canfar-agents TAG=…"]
  S3 --> S4["make test-canfar-ray TAG=…"]
```

**Interactive HTTP smoke** (works when headless scheduling is unhealthy):

```bash
TAG=$(date -u +%y.%m)
make test-canfar-session IMAGE=terminal TAG=$TAG
make test-canfar-session IMAGE=studio TAG=$TAG
make test-canfar-session IMAGE=vscode TAG=$TAG
make test-canfar-session IMAGE=marimo TAG=$TAG
make test-canfar-session IMAGE=notebook TAG=$TAG
make test-canfar-session IMAGE=openresearch TAG=$TAG
make test-canfar-session IMAGE=openscience TAG=$TAG
```


**OpenResearch notes:** Image compiles the latest commit of [alphaXiv/openresearch-cli](https://github.com/alphaXiv/openresearch-cli) (default branch; the Ray Jobs backend ships upstream since v0.1.88). Startup defaults compute to Ray when a manager Jobs URL is already known; the AstroAI hub **Start batch compute** button ensures an autoscaling ray-manager and wires OpenResearch. Since v0.2.10 orx only accepts a loopback Host and a matching Origin; `orx-canfar-proxy.py` presents both for same-origin browser traffic (including WebSockets, which Chromium sends without `Sec-Fetch-Site`) and prefixes the `/_orx/` control paths, so re-run a browser check behind the session path when the upstream CLI moves. See [USAGE.md](USAGE.md).

**OpenScience notes:** Built from the latest commit of `synthetic-sciences/openscience` (default branch) with `patches/openscience/*.patch`, so the web workspace works under the session path; re-check the patch applies when a build fails on `git apply`. The science venv (`config/science-py.txt`) adds the astropy-affiliated reduction, planning, cube, extinction and sampling packages. The wrapper points OpenScience's managed kernel environment (`<data>/conda/envs/python`) at that venv, with the micromamba binary it pins, so kernels get the astronomy stack instead of a ~2 GB conda download on `/arc`; packages the agent installs go to a per-project directory under the data dir. An environment a user already downloaded is left in place (delete `~/.openscience/conda` to switch), and `MICROMAMBA_*` in the Dockerfile must follow OpenScience's pin on bumps. Startup runs `canfar lab agent setup openscience` (astroai MCP with CADC/VO tools, CANFAR instructions, astronomy skills under the `astronomy` category, an `astronomy` specialist agent, `/find-data`, `/save-results`, `/scale-out` and `/astro-check` commands, approval gates for cluster/job tools, sandbox off because the image has no bubblewrap). Agent and command files the user edits are kept on later setups. Setting `ASTROAI_LLM_BASE_URL` and `ASTROAI_LLM_MODELS` (comma-separated, optional `ASTROAI_LLM_API_KEY`) in the environment or `~/.canfar/lab/.env` adds an OpenAI-compatible `canfar` provider. Group skills are picked up from a trusted project's `.openscience/skills/`. Startup restarts the server when model keys are saved in the hub. `~/.openscience` is leased to one live session; a second concurrent session uses `$SCRATCH/.openscience`. Session state and logs: `$SCRATCH/.openscience-$USER/`. Like every session image it carries the Ray Jobs client (`config/ray-deps.txt` pin) in `/opt/canfar` for the `job_*` tools, and bakes `RAY_IMAGE_TAG=<TAG>` so `cluster_start` launches `ray-manager`/`ray-worker` at the same tag: build release images with `BUILD_TAG=<tag>` (as for `ray-manager`); a `local` build falls back to `latest`.

**Agent auto-setup:** UI kinds (`openresearch`, `vscode`) default `ASTROAI_LAB_AGENT_SETUP=bg` when unset. **Marimo** stays opt-in for full setup (startup still runs `agent setup marimo` only). Terminal stays opt-in. Failures never block the main UI; see `~/.canfar/lab/agent-setup.log`. Studio restores agents from its Settings tab instead.

**Studio notes:** every build installs the newest `@deepseek-ai/dsh` (highest
semver across npm dist-tags, `scripts/dsh-newest.sh`; `make build-studio`
passes it as `DSH_VERSION` so the layer cache follows releases). Startup runs
`canfar-lab studio --prepare --profile canfar --no-install`, then dsh on
loopback `:3080`, `canfar lab web` (Settings) on `:4792` and
`studio-canfar-proxy.py` on `:5000`; JupyterLab, marimo and VS Code start the
first time their tab is opened. State and logs: `$SCRATCH/.dsh-$USER/`. Needs
`canfar-lab` with `canfar lab web`; `make` installs a wheel from
`../canfar-lab/dist` when there is one (`CANFAR_LAB_DIST`). See [STUDIO.md](STUDIO.md).

**Home quota readings:** Prefer CephFS xattrs over raw `df` (canfar-lab `disk_usage`). `ceph.dir.rbytes` can lag after writes — expected Ceph behavior. Base ships `getfattr`/`setfattr`, `getfacl`/`setfacl`, `dust`, `eza` (`-@` xattrs), `ncdu`, and `findmnt` for session-side probes (see USAGE Storage).

**Headless in-image verify** (`canfar-verify.sh`):

```bash
CANFAR_TEST_QUICK=1 make test-canfar IMAGE=base TAG=$(date -u +%y.%m)
```

`test-canfar.sh` waits for completion and expects `All checks passed.` in logs.

**Agent verb-surface probe (run after EVERY image push):**

```bash
make test-canfar-agents TAG=$(date -u +%y.%m)
```

Runs `canfar-verify.sh --agents` in a headless `base` session, which invokes
`canfar-verify-agents.sh --setup` — the full agent verb surface
(`setup`, `verify`, `plugins list`, registry verbs)
**without** the slow 16-tool install loop. This is the lightweight gate that
verifies agents work out of the box on CANFAR after each release; run the
full `make test-canfar IMAGE=base` (installs) plus `make test-canfar-ray`
before major releases.

This probe is **operator-invoked** — the CI workflow (`ci.yml`) is Docker-free
by design and never touches CANFAR. Treat `make test-canfar-agents` as a
required step in the release checklist, same as `test-canfar` / `test-canfar-ray`.
If status stays **Pending** with no Start Time for `CANFAR_PENDING_STUCK_SECS`
(default **120**), the script fails fast. Note: this is the documented
upstream **Skaha headless-scheduling flake**
([opencadc/science-platform#1124](https://github.com/opencadc/science-platform/issues/1124)),
**not** a concurrent-session quota lock — session quotas do not apply to
headless kinds. (See [Platform notes](#platform-notes-headless-pending).)

**Ray:**

```bash
make test-canfar-ray TAG=$(date -u +%y.%m)
make test-canfar-ray-gpu TAG=$(date -u +%y.%m)
```

Create ray-manager with **≥8 GiB** when exercising Ray Jobs / Dashboard (smaller
managers often OOM). Details: [RAY.md](RAY.md).

## Platform notes (headless Pending)

Intermittent Skaha **headless** sessions can remain Pending indefinitely
(Start Time / Connect URL unknown) while contributed and notebook sessions start
for the same user. That blocks `test-canfar.sh` worker probes and Ray preflight.

Tracked upstream:
[opencadc/science-platform#1124](https://github.com/opencadc/science-platform/issues/1124).

While headless is unhealthy:

1. Prefer `make test-canfar-session` for contributed/notebook gates.
2. Set `CANFAR_RAY_SKIP_PREFLIGHT=1` to exercise Ray manager UI without the probe.
3. Keep concurrent contributed/notebook sessions low. Headless kinds are
   **quota-exempt** — a stuck Pending headless job is the Skaha scheduling
   flake, not a quota lock. Prune only for hygiene, not to free quota slots.

## Diagnostics users can share

| Command / path | Use |
|----------------|-----|
| `canfar logs <session-id>` | Container stdout/stderr — look for `[astroai-boot]` breadcrumbs |
| `~/.canfar/lab/boot.log` | Same trail on `/arc/home` (still readable after the pod is gone) |
| `~/.canfar/lab/agent-setup.log` | Background `canfar lab agent setup` detail |
| `canfar lab status --json` | Quotas, projects, `canfar ps` |

Failed / crashed sessions: `canfar logs` keeps Skaha’s copy of stderr until the
session record ages out. Prefer grepping `[astroai-boot]` for `common-init:ERR`,
`session:exit rc=`, and `agent setup failed`. If the session was deleted,
`boot.log` on home is the durable copy.

## Agents and quota (operator view)

- Agents install on demand via `canfar lab agent install` into `$SCRATCH/.local/bin`
  (`CANFAR_LAB_BIN_DIR`) — prefer that over baking agent binaries into images
  or installing onto `/arc` home (NFS is too slow). Skills:
  `npx skills add astroai/canfar-skills`.
- **Plugins vs skills:** images install the latest `canfar-lab` from PyPI (`config/canfar-lab.txt`). That package's plugins are **MCP / tools / rules only**. Skill packs (`SKILL.md`) install via `npx skills add astroai/canfar-skills` (skills.sh), not `canfar lab agent plugins`.
- **Release order:** publish `canfar-lab` to PyPI first, then rebuild/push images (builds resolve the latest release; the PyPI JSON `ADD` busts the layer cache).
- Quota warnings fire at session start and via `canfar lab status` (≈80 / 90 / 95%).
- User data lifecycle (`canfar lab save`, `canfar data`) is documented for users in [USAGE.md](USAGE.md).

## User-facing docs

Point end users at [USAGE.md](USAGE.md) (also `/opt/astroai/USAGE.md` in sessions).
