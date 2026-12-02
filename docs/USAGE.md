# Session user guide

How to use **AstroAI** session images on the
[CANFAR Science Platform](https://www.opencadc.org/canfar/).

This file ships inside images as `/opt/astroai/USAGE.md`.

| You want… | Read |
|-----------|------|
| This page | First session, storage, Ray, troubleshooting |
| `canfar lab` command detail | [canfar-lab USAGE](https://github.com/astroai/canfar-lab/blob/main/docs/USAGE.md) · `canfar lab --help` |
| Ray operators | [RAY.md](RAY.md) |
| Platform CLI | [opencadc.github.io/canfar](https://opencadc.github.io/canfar/) |

## Scientist card

1. Portal → launch **studio** (coding portal). Use **improc-studio** when the image-processing stack should be the default Python, or **specproc-studio** for spectroscopy. **openscience** and **openresearch** are the research workspaces.
2. Inside: `canfar lab --help` · `less /opt/astroai/USAGE.md`
3. Work under `$SRCDIR` (same as `$WORK`; `/scratch/src` on CANFAR so container OOM does not wipe it) and `/scratch` (data/caches).
4. Persist to `/arc/home` or `/arc/projects` before the session ends (`canfar lab save` / `git push`).
5. `canfar lab save` snapshots your code (branches and unpushed work), environments, agent chats and open tabs to `~/.canfar/lab/snapshots/` on `/arc/home`; `canfar lab resume` brings the newest back in the next session (Studio does it at start).

The first interactive shell on a new image prints `/opt/astroai/whats-new.txt` once per account (stamp: `~/.canfar/lab/whats-new-seen`). Later shells stay quiet. Notebook, Studio, and VS Code show it when you open their terminal. Set `ASTROAI_WHATS_NEW=0` to skip it.

### Home base: CANFAR Studio

1. Launch **`studio`** with tag `latest` (or the current `YY.MM` release).
2. Open the connect URL. The tab strip ([STUDIO.md](STUDIO.md)):
   - **Chat** — the coding agent (dsh); add an API key in Settings first
   - **Terminal** — ghostty-web + tmux
   - **JupyterLab**, **marimo**, **VS Code** — started the first time you open them
   - **⚙ Settings** — API keys, agents (Claude Code, Codex, …), code folder, saves
3. Team review: pick the **CANFAR Studio Team** preset in Chat (or `canfar lab studio review` headless).
4. Laptop: `canfar lab studio` (dsh only, no tab strip).

```bash
canfar create --name studio contributed images.canfar.net/astroai/studio:latest
```

### Alternate home base: AstroAI hub (openresearch)

1. Launch **`openresearch`** with tag `latest` (or the current `YY.MM` release).
2. Open the connect URL. The top-right **AstroAI** pill links to:
   - **Terminal** — ghostty-web + tmux (`/astroai-terminal/`; **← OpenResearch** returns)
   - **AstroAI** — hub at `/astroai-agents/` (or append that path yourself)
   - **Compute** — batch jobs and Ray on the hub (`/astroai-agents/#compute`)
3. In the hub (one screen):
   - **Start batch compute** — autoscaling ray-manager, wires OpenResearch (when on openresearch)
   - Agent table — same columns as `canfar lab agent list` (Agent, Bin, Cfg, Where, Ver). **Install** puts the CLI on `$SCRATCH/.local/bin`; **Setup** writes that agent's config, skills dirs, and default MCP/rules/tools on `/arc/home`. Skill packs: `npx skills add astroai/canfar-skills`
   - Status shows CANFAR auth, manager Running/Pending, wire state, Jobs URL
   - **← Back** returns to the main UI
4. Run experiments in OpenResearch — default compute is already CANFAR batch. Put shared I/O on `/arc` (`/scratch` is per-pod only).
5. Power users: `canfar lab agent …` from the Terminal link; cluster ops on ray-manager.

```bash
canfar login   # once, from terminal — persists under /arc/home
canfar create --name orx contributed images.canfar.net/astroai/openresearch:latest
canfar open <session-id>
# Hub: …/astroai-agents/ → Start batch compute
```

---

## Storage (remember scratch)

| Tier | Path | Lifetime | Shared across sessions? |
|------|------|----------|-------------------------|
| Source | `$SRCDIR` (`$WORK`, `/scratch/src`) | Session (survives container OOM) | No |
| Scratch | `/scratch` (`SCRATCH`) | Session | **No** — other sessions cannot see it |
| Home | `/arc/home/<you>` | Persistent | **Yes** |
| Projects | `/arc/projects/<group>` | Persistent | **Yes** (group ACLs) |

`/scratch` is fast and private to **this** session. Use `/arc/projects/…` (or home) when another session needs the same files live; move with `canfar data` (platform archive I/O).

**Home quota %:** CANFAR homes use CephFS directory quotas (`ceph.quota.max_bytes`). `canfar lab status` prefers those xattrs; `ceph.dir.rbytes` can lag a few seconds after large writes — that is Ceph MDS accounting, not a frozen UI cache. Refresh with `canfar lab status`. Classic `quota`/`repquota` do **not** see Ceph directory quotas — use `getfattr` or `canfar lab status`.

```bash
canfar lab status
# CephFS home quota (prefer over df on /arc/home)
getfattr -n ceph.quota.max_bytes -n ceph.dir.rbytes "$HOME"
# Shared project: who can write + ACL + space
id; groups
getfacl /arc/projects/mygroup
eza -la@ /arc/projects/mygroup    # -@ shows xattrs; use getfacl for ACLs
df -h /scratch /arc/projects/mygroup
dust -d 1 /arc/projects/mygroup   # or: ncdu /arc/projects/mygroup
findmnt /arc /scratch
canfar data stage /arc/projects/mygroup/raw
canfar data sync /scratch/out /arc/projects/mygroup/out
```

---

## Ray (first-class)

**Preferred:** from openresearch, AstroAI hub → **Start batch compute**.
That launches an autoscaling **ray-manager** and wires OpenResearch. Jobs with
`--cpus` add workers.

Manual path: `canfar lab cluster start`, or launch
**ray-manager** from the portal and open Connect URL.

```bash
# AstroAI hub → Start batch compute
# or:
canfar create --name astroai-compute --cpu 2 --memory 8 contributed images.canfar.net/astroai/ray-manager:latest
# or: canfar lab cluster start
canfar lab run train.py --cpus 2 --memory 8GiB
```

Dashboard: `connectURL/dashboard/`. Full detail: [RAY.md](RAY.md). Prefer manager memory **≥8 GiB**.

### OpenResearch → Ray (`orx exp run --backend ray`)

`openresearch` defaults compute to CANFAR batch (Ray Jobs under the hood). Preferred path:

1. AstroAI hub → **Start batch compute** — autoscaling manager, wires Settings.
2. Set agent API keys in agent configs / OpenResearch settings (not in the hub).
3. Run experiments in OpenResearch (no `--backend` needed once defaulted).

Manual fallback: Settings → Compute → Ray, then **Start batch compute**. Cluster lifecycle stays on that button / the AstroAI hub, not a CANFAR card in upstream OpenResearch.

Snapshots go to `~/.canfar/lab/snapshots/` (or `/arc/projects/<group>/…` via `canfar lab save --to` / `resume --from`). Ray workers join with the image venv; restore a save in an interactive session if you need that stack on `$SRCDIR`.

---

## Everyday `canfar lab`

```bash
canfar lab init mylab          # or clone owner/repo
canfar lab save mylab
canfar lab resume mylab --yes
canfar lab cluster start
canfar lab run train.py --cpus 2
canfar lab agent setup         # once (UI sessions auto-run in background; terminal opt-in)
canfar lab agent install claude
canfar-lab kernel ensure       # notebook
```

Compilers and editors are in interactive images; put CUDA/ML stacks in your pixi/uv project locks.

---

## Session notes

| Image | Notes |
|-------|-------|
| `terminal` | ghostty-web + tmux on `:5000` |
| `notebook` | JupyterLab `:8888` (not in `build-all`). Stock Skaha may run platform Jupyter CMD — AstroAI `startup-notebook.sh` only with a platform override ([OPERATORS.md](OPERATORS.md)) |
| `improc-terminal` / `specproc-terminal` | Same as `terminal` on the improc/specproc science PATH (not in `build-all`) |
| `improc-notebook` / `specproc-notebook` | Same as `notebook`; default kernel is the science venv (not in `build-all`) |
| `vscode` | OpenVSCode on `:5000` (not in `build-all`) |
| `marimo` | Reactive `.py` notebooks; starter seeded once under `$SRCDIR/notebooks` (not in `build-all`) |
| `openresearch` | Autoresearch UI (`orx`) on `:5000`; top-right pill → Terminal (`/astroai-terminal/`), AstroAI hub (`/astroai-agents/`), Compute |
| `openscience` | OpenScience research workspace on `:5000` with the astroai CADC/VO tools and astronomy Python; bottom-right pill → hub (`/astroai-agents/`) and Compute |
| `studio` | CANFAR Studio on `:5000`: Chat, Terminal, JupyterLab, marimo, VS Code and Settings tabs — see [STUDIO.md](STUDIO.md) |
| `improc-studio` | Same studio on the improc stack. Default Jupyter kernel and marimo use `/opt/astroai/venv/improc` |
| `specproc-studio` | Same studio on the specproc stack. Default Jupyter kernel and marimo use `/opt/astroai/venv/specproc` |
| `ray-manager` | Cluster UI + Ray head; see Ray section |
| `improc` | Headless FITS/HDF5 image-processing CLIs — see [Image processing (`improc`)](#image-processing-improc) |

CADC clients (`cadcget`, `vls`, …) are on PATH from `/opt/canfar`.

---

## Image processing (`improc`)

| Image | Use |
|-------|-----|
| `improc` | Headless batch |
| `improc-studio` | Studio (Contributed, :5000). Kernel **Python 3 (improc)** and marimo use the science venv (healpy/galsim/…) |

PATH includes `/opt/astroai/venv/improc/bin`, sourcextractor++, and SkyMaker.

| Area | Tools |
|------|--------|
| Detection / catalog | `source-extractor` (`sextractor`), sourcextractor++, `scamp`, `tractor` |
| IRAF 2.18 (+ NOAO) | `cl` (classic CL), `ecl` / `irafcl` (ECL) |
| Deblending / scene modeling | `scarlet`, `scarlet2` (JAX) |
| Simulation | `skymaker`, `stuff` |
| Cosmic rays / clean | `astroscrappy`, `lacosmic`, `ccdproc` helpers |
| Contaminant masks | `maximask`, `maxitrack` (same science venv; pulls TensorFlow) |
| DIA (difference imaging) | **`sfft`**, `zogyp` (modern; not HOTPANTS) |
| Mask / weight | `weightmask`, `weightmask-reconstruct-sky`, `weightwatcher`, `missfits`, gnuastro `astnoisechisel` / `astsegment` |
| Astrometry / WCS | `twirl`, `astrometry.net`, `tweakwcs`, `torchsky` (torch-native WCS / sky geometry) |
| PSF | `psfex`, `piff`, gnuastro `astscript-psf-*`, `galfit`, `imfit` |
| Morphology / galaxy fitting | `statmorph`, `petrofit`, `galight` (+ `lenstronomy`) |
| Mosaic / coadd | `swarp`, `montage`, `theli`, `reproject` |
| Spherical / HEALPix | `healpy`, `healsparse`, `astropy-healpix`, `mocpy`, `hpgeom`, `torchsky` |
| Regression / UQ | `torchregress` (losses, calibration, conformal; `torchregress-health`) |
| General imaging / archives | `scikit-image`, `opencv` (`cv2`), `astroquery`, `montage-wrapper` |
| Pretty pictures | `stiff`, `fitspng`, `fitscut`, `astconvertt`, ImageMagick |
| FITS / HDF5 / tables | cfitsio utils, `fitsverify`, `topcat`/`stilts`, `pqrs`, `h5dump`, `torchfits` (FITS↔tensor; CUDA torch for GPU reads) |

Science Python lives in `/opt/astroai/venv/improc` (on PATH): one Python 3.13
environment. torch (`torchfits` / `torchsky` / `torchregress`), TensorFlow
(MaxiMask), and JAX (scarlet2) share one CUDA 12 toolkit (`torch==2.14.1+cu126`).
ngmix is imported with that same interpreter.
sourcextractor++ and SkyMaker (`sky`, `skymaker`) are binaries on PATH.

IRAF: run `cl` or `ecl` from any folder. Your IRAF state lives in
`~/.iraf/` (`uparm`, `imdir`, `cache`); the global login file is
`/etc/iraf/login.cl`, so no `mkiraf` is needed. Put your own settings in
`~/.iraf/loginuser.cl`, or in `loginuser.cl` in a project folder. An old
`login.cl` made by `mkiraf` in the folder you start from overrides the
global one; if the CL reports "Error while reading login.cl", move it aside.
IRAF scratch files (`tmp$`) go to `$TMPDIR`, or `/tmp` when that is missing.

A complete Stuff → SkyMaker → SExtractor simulation workflow (generate a
synthetic galaxy field, render it, extract sources) is in
`examples/improc/simulate_field.sh` — see `examples/improc/README.md`.

---

## Spectroscopy (`specproc`)

Published as `images.canfar.net/astroai/specproc`. The image includes
pPXF (no redistribution) and MOOG (no redistribution grant).

| Image | Use |
|-------|-----|
| `specproc` | Headless batch |
| `specproc-studio` | Studio (Contributed, :5000). Kernel **Python 3 (specproc)** and marimo use the science venv |

Input is a reduced 1D spectrum. No instrument pipelines.

| Area | Tools |
|------|--------|
| Stellar atmospheres | Julia `Korg` (+ `Korg.Fit`), Turbospectrum NLTE (`babsma_lu`, `bsyn_lu`), TSFitPy, `synspec` / `synple`, `moogpy`, `pymoog`, pyKurucz (`/opt/astroai/pykurucz`), iNNterpol (`/opt/astroai/iNNterpol`) |
| GPU synthesis / fitting | Payne Zero (`payne-zero-atmosphere`, `payne-zero-synthesis`, `payne-zero-fit-apogee`; CUDA torch) |
| Population / SED | FSPS (`SPS_HOME=/opt/astroai/fsps`), `astro-prospector`, `astro-sedpy`, `astroARIADNE` |
| Fitting | `pysme-astro`, pPXF, FERRE (`ferre`) |
| Spectrum Python | `specutils`, `specreduce`, `pyspeckit`, `spectres`, `lmfit` |
| Nidever | `thedoppler`, `annieslasso` (`thecannon`), `fraunhofer`, `roland`, `starlyte` |
| Dynamics / chemical evolution | Agama, VICE |

The 2009 autoMOOG program has no public source. The image installs `pymoog`
and keeps the MOOG binary at `/opt/astroai/pymoog-home/.pymoog`. Login shells
symlink `$HOME/.pymoog` there when the user does not already have one.
pymoog's line lists and model grid are the mount, not that tree.

Line lists, atmosphere grids, FSPS libraries, and filter catalogs are one
readonly tree, mounted at `/specproc-data` (`SPECPROC_DATA`). The image
symlinks each package at that tree. Packages that read the same files share
one directory: `synspec` and `synple` both use `linelists/synspec/`. Products
that only share a name (FSPS MIST isochrones, the `isochrones` package's MIST
tables, raw MARCS, Korg's HDF5 atmospheres, pymoog's model pickles) sit next
to each other so a second copy is not required.

```text
/specproc-data/
  linelists/synspec/     gfATO.19.11  gfMOLsun.20.11  gfTiO.20.11  H2O-8.20.11
  linelists/pymoog/      pymoog VALD and Kurucz lists
  linelists/kurucz/      gfallvac.latest
  atmospheres/korg/      SDSS_MARCS_atmospheres.h5
                         resampled_cool_dwarf_atmospheres.h5
                         MARCS_metal_poor_atmospheres.h5
  atmospheres/marcs/     raw MARCS models (Turbospectrum, TSFitPy)
  atmospheres/pymoog/    pymoog model grid
  atmospheres/nlte/      Turbospectrum NLTE departure grids
  fsps/SPECTRA/          C3K, MILES, and the other FSPS libraries
  fsps/ISOCHRONES/       MIST and the other FSPS isochrones
  fsps/nebular/
  fsps/dust/
  filters/sedpy/
  filters/pyphot/        new_filters.hd5  synphot_nonhst.hd5
  models/ariadne/grids/  ARIADNE grid index
  models/ariadne/spectra/  PHOENIX, BT-Settl, Kurucz spectra (ARIADNE_MODELS)
  isochrones/            MIST bolometric corrections (ISOCHRONES)
  dustmaps/              dustmaps data_dir
  grids/ferre/           FERRE model grids
  payne-zero/source_catalogs/  Payne Zero atomic and molecular line catalogs (7.3 GB)
```

Build the shared synspec/synple lists on the mount with
`/opt/astroai/share/specproc/synspec-linelists.mk` (it fetches
`gfATO.19`, `gfMOLsun.20`, `gfTiO.20`, and `H2O-8.20` and runs `list2bin`).
Korg's built-in line lists stay in the Julia package. Its atmosphere HDF5
files do not, and Korg opens them while the package loads, so `using Korg`
needs `atmospheres/korg/` on the mount. The first successful load compiles
into `$SCRATCH/julia-compile` (or `/tmp/julia-compile`); that cache is not
in the image.

pyKurucz ships the kurucz-a1 emulator weights. `lines/gfallvac.latest` points
at `linelists/kurucz/gfallvac.latest`. The ~5 GB molecular / `gfpred` set is
not in the image. Copy the checkout onto a writable disk, then:

```bash
git lfs pull --include="lines/gfallvac.latest"
python scripts/download_data.py
```

Pass that catalog path to `synthe_py`. iNNterpol reads its weights from the
working directory: `cd /opt/astroai/iNNterpol` for ATLAS9, or
`iNNterpol_MARCS` / `iNNterpol_PHOENIX` for the other grids.

Payne Zero (`/opt/astroai/payne-zero`, BSD-3) computes 1D LTE atmospheres on
CPU and synthetic spectra on GPU (`torch` CUDA 12, the same line as improc).
The physics tables and initializer checkpoints are in the image; the line
catalogs are `payne-zero/source_catalogs/` on the mount. Stage them once from
a full checkout:

```bash
git clone https://github.com/tingyuansen/payne-zero.git && cd payne-zero
git lfs pull --include="source_data_files/source_catalogs/**"
rsync -a source_data_files/source_catalogs/ /specproc-data/payne-zero/source_catalogs/
```

Numba kernels and synthesis caches build on first use (10–20 min) into
`$SCRATCH/payne-zero/`. Set `PAYNE_ZERO_NUMBA_CACHE_DIR` and
`PAYNE_ZERO_SYNTHESIS_CACHE_DIR` to a `/arc/projects` folder to keep them
between sessions. Fast synthesis from labels:

```bash
payne-zero-synthesis --effective-temperature 5777 --log-surface-gravity 4.44 \
  --metallicity 0 --alpha-enhancement 0 --microturbulence-km-s 1 \
  --wl-start-nm 500 --wl-end-nm 510 --r-grid 20000 --out sun.npz
```

`fetch_spectra_cache` writes into the image venv, which session users cannot
update. Put the ARIADNE spectra on the mount instead.
`pyrre` and CPU torch are not installed. iNNterpol and `starlyte`'s FERRE
emulator import torch when they run; install torch in the session if you need
them. The iNNterpol weights are in the checkout.

Agama is compiled into the image (actions, Schwarzschild models, self-consistent
galaxies). Its sources are BSD/MIT; the GSL-linked library is GPL. VICE is the
chemical-evolution integrator. galpy and gala are ordinary wheels and are not
baked in.

```bash
export SPS_HOME=/opt/astroai/fsps
export SPECPROC_DATA=/specproc-data
export JULIA_PROJECT=/opt/astroai/julia/korg
export TURBOSPECTRUM_ROOT=/opt/astroai/Turbospectrum_NLTE
export TSFITPY_ROOT=/opt/astroai/TSFitPy
```

---

## Diagnostics / troubleshooting

```bash
canfar lab status --json
```

| Symptom | Action |
|---------|--------|
| Other session missing `/scratch` files | Expected — scratch is session-private; use `/arc/projects` or `canfar data` |
| Lost files after session end | Persist to `/arc` next time (`canfar lab save` / `git push` / `canfar data`) |
| Home quota full | `canfar lab status` / `getfattr -n ceph.quota.max_bytes -n ceph.dir.rbytes "$HOME"` — prune home; large data → project or `/scratch` |
| Session stuck **Pending** | `canfar ps` / events; contributed quota ≈3; headless Pending is often a Skaha flake ([OPERATORS](OPERATORS.md#platform-notes-headless-pending)) |
| Session **Failed** / UI never opens | `canfar logs <id>` — grep `[astroai-boot]`; also `~/.canfar/lab/boot.log` on home |

---

## Related

- [canfar-lab](https://github.com/astroai/canfar-lab) — `canfar lab` (`cluster` / `run` / `save` / `resume` / `agent`)
- [OPERATORS.md](OPERATORS.md) · [CONTRIBUTING.md](CONTRIBUTING.md) · [RAY.md](RAY.md)
