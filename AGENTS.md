# AGENTS.md

Operating guidance for coding agents and maintainers working in `astroai/canfar-containers`.

## Mission

`canfar-containers` builds and maintains session and platform container images for astronomy and machine learning on the [CANFAR Science Platform](https://www.opencadc.org/canfar/). Images are published to Harbor under `images.canfar.net/astroai/<image>:<tag>`.

## Stack and Architecture

- **Bake Graph (`docker-bake.hcl`):**
  - Untagged `python` stage: Python 3.13 slim + uv, pixi and micromamba at pinned versions (`UV_VERSION`, `PIXI_VERSION`, `MICROMAMBA_VERSION` ARGs). `PYTHON_VERSION` (Make/bake, default `3.13`) is the single shared CPython for `base`, `ray-worker`, `ray-manager`, `improc`, and `specproc`: one ABI, no uv-managed second interpreter (`UV_PYTHON_DOWNLOADS=never`).
  - `base`: apt CLIs, Node LTS, `/opt/canfar` (CADC clients, `canfar-lab`, the Ray Jobs client at the `config/ray-deps.txt` pin). Session-type label `headless`.
  - `make build-all` builds the release group: `base`, `improc`, `specproc`, `openscience`, `openresearch`, `ray-worker`, `ray-manager`, `studio`, `improc-studio`, `specproc-studio`, `terminal`. Per image: `make build-<name>` (also `build/<name>`).
  - `studio` (**CANFAR Studio**) is the studio Dockerfile on `base`: dsh Chat, Terminal, JupyterLab, marimo, VS Code and Settings (`canfar lab web`) behind `scripts/lib/studio-canfar-proxy.py` on :5000 (docs/STUDIO.md). `improc-studio` and `specproc-studio` reuse that Dockerfile with `improc` or `specproc` as the parent; that science venv is the default Jupyter kernel and the marimo interpreter.
  - `ray-worker` and `ray-manager` are both FROM `base` and run Ray from its `/opt/canfar` (one venv, `ASTROAI_RAY_VENV`); `ray-worker` is a thin layer (scripts + entrypoint).
  - `improc` and `specproc` are also Ray worker images: Ray at the same pin in their science venv (`ASTROAI_RAY_VENV`), worker scripts at the `ray-worker` paths, entrypoint unchanged (workers run `cmd=/opt/astroai/bin/start-ray-worker.sh`). There is no `ray-worker-improc` any more.
- **Ray Stack (`ray/`):**
  - FastAPI-based Ray cluster manager app (`ray/manager/`) and worker lifecycle helpers (`ray/worker/`). `canfar lab cluster start` launches the manager headless by default (docs/RAY.md).
  - **Cluster ABI:** manager and worker use the same `PYTHON_VERSION` and the exact `ray[default]==…` pin in `config/ray-deps.txt` (Ray requires matching Ray + Python on every node). Other deps still float; bump the Ray pin and `make build-ray` together.
- **Session startup:** `/skaha/startup.sh` → `/cadc/startup-<kind>.sh`, which sources `scripts/common-init.sh` (profile, cache dirs, `canfar-lab env export`, agent layout) under `bash -e`. Startup must survive a full `/arc` home, a uid with no passwd entry, and a missing `/scratch`. Contributed UIs bind :5000 early (Skaha liveness), serve under `/session/contrib/<id>/` with relative URLs, and keep their own services on loopback.
- **PATH:** headless jobs get only the image PATH (no profile): `base` appends `/opt/canfar/bin`; `improc`/`specproc` put their venv first. Shells and startups put `/opt/canfar/bin:/opt/astroai/bin` first (`scripts/astroai-profile.sh`), then the science venv ahead of it (`scripts/{improc,specproc}-profile.sh`).
- **In-Session Integrations:**
  - The `canfar lab` CLI (package `canfar-lab`): `config/canfar-lab.txt` (floor `>=0.10.0`, newest PyPI release at build; the PyPI JSON `ADD` busts the layer). `base` installs a wheel from `../canfar-lab/dist` instead when there is one (`CANFAR_LAB_DIST`; empty means PyPI); the Ray images also hold it within `config/ray-lab.txt`.
  - Writable CADC environment (`/opt/canfar`).
- **No package lockfiles:** Python deps float at image build from `config/*.txt` (same model as improc/specproc), except the deliberate Ray pin above. Tool binaries (Node, llama.cpp, starship, glow, …) are pinned with sha256 in the Dockerfiles.

## Verification Commands and Tiers

### 1. Fast Static & Host Tests (Docker-Free — Pre-Push Gate)

Run these before any commit or push. They require no Docker daemon:

```bash
make lint
```

This runs:
- `make lint-doc-quota`: Verifies doc assertions.
- `make lint-shell`: shellcheck (warnings and errors) on the shell scripts; skipped when shellcheck is missing.
- `make test-host`: Docker-free host self-checks (session shell scripts, proxies, peek/osc52, agent-wizard unit tests, Starship prompt configuration). Shell behaviour belongs in `scripts/lib/test_session_shell.sh` when it can be checked without Docker.

Ray manager unit tests:
```bash
(cd ray/manager && uv sync --group dev && uv run ruff check . && uv run pytest tests/ -q)
```

### 2. Docker Local Smokes

Requires Docker with buildx:

```bash
make build-all BUILD_TAG=local
make test-local           # local smoke test on all session images
make test-improc-local    # verify astronomy improc CLIs
make test-studio-local    # Studio Connect + tabs (build-studio first; optional local canfar-lab wheel)
make test-ray SMOKE=1     # fast Ray container & UI smoke
```

## Agent PR Hygiene and Rules

1. **Agent-Neutral Instructions:** All agents (Antigravity, Cursor, Codex, Claude, OpenCode, Pi) use this `AGENTS.md` as the single canonical repository guide. Do not create agent-specific instruction duplicates.
2. **Float at build:** Do not reintroduce committed Python lockfiles (`*.lock` under `config/` for pip, or `ray/manager/uv.lock`). The container `TAG` is the user-facing pin.
3. **No Secrets / Local Tags:** Never commit API keys, `.env` files, or production Harbor credentials.
4. **Minimal Diffs:** Batch mechanical refactors and avoid noisy whitespace or formatting-only changes across unrelated files.
5. **Follow `~/src/AGENTS.md`:** Ship changes via GitHub pull requests against `astroai/canfar-containers`.

## Env hygiene

- Prefer `pixi run` / `pixi run python` over bare `python3` when Pixi exists.
- Never `pip install --user` or install into `~/.local` / `$HOME/.local` (esp. CANFAR `/arc/home`).
- Headless/batch: `export PYTHONNOUSERSITE=1` and `unset PYTHONPATH`.
- Publish/launch under `images.canfar.net/astroai/*` — **never** recommend `skaha/*` for AstroAI sessions.
- On CANFAR: read skill `canfar-lab-workflow` (mounts, quotas, resources, headless, ports).
