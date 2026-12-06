#!/bin/bash
# Local smoke for the specproc image family:
#   images.canfar.net/<owner>/specproc:<tag>
#   .../specproc-studio:<tag>
set -euo pipefail

TAG="${1:-local}"
OWNER="${OWNER:-astroai}"
REGISTRY="${REGISTRY:-images.canfar.net}"
PREFIX="${REGISTRY}/${OWNER}"

missing=0
check_image() {
    local name="$1"
    local extra="$2"
    echo "=== ${PREFIX}/${name}:${TAG} ==="
    docker run --rm "${PREFIX}/${name}:${TAG}" bash -lc "
        set -euo pipefail
        source /etc/profile.d/specproc.sh
        for c in julia babsma_lu bsyn_lu ferre; do
          command -v \"\$c\" >/dev/null || { echo \"MISSING: \$c\"; exit 1; }
        done
        test -s \"\${SPS_HOME}/data/emlines_info.dat\"
        test -L \"\${SPS_HOME}/SPECTRA\"
        test -L \"\${SPS_HOME}/ISOCHRONES\"
        test ! -d /opt/astroai/julia/depot/compiled
        grep -q Korg \"\${JULIA_PROJECT}/Project.toml\"
        python3 - <<'PY'
import pathlib
sp = next(pathlib.Path('/opt/astroai/venv/specproc/lib').glob('python*/site-packages'))
a = sp / 'synple' / 'linelists'
b = sp / 'synspec' / 'linelists'
assert a.is_symlink() and b.is_symlink(), (a, b)
assert a.readlink() == b.readlink() == pathlib.Path('/specproc-data/linelists/synspec')
PY
        assert-image-python /opt/astroai/venv/specproc/bin/python
        HOME=/opt/astroai/pymoog-home /opt/astroai/venv/specproc/bin/python /opt/astroai/specproc-smoke.py
        # Ray worker image: Ray at the stamp's version in the specproc venv (and
        # the same in /opt/canfar for canfar-lab), worker scripts in place.
        want=\$(tr -d '[:space:]' </opt/astroai/ray-version.txt)
        test \"\${ASTROAI_RAY_VENV}\" = /opt/astroai/venv/specproc
        test -x /opt/astroai/bin/start-ray-worker.sh
        test -x /opt/astroai/bin/ray-network-probe.sh
        test -r /opt/astroai/lib/ray-version.sh
        test \"\$(/opt/astroai/venv/specproc/bin/python -c 'import ray, torchfits, xmatcher, torchgaiaxp; print(ray.__version__)')\" = \"\${want}\"
        test \"\$(/opt/canfar/bin/python -c 'import ray; print(ray.__version__)')\" = \"\${want}\"
        echo \"PASS: Ray \${want} worker in the specproc venv\"
        ${extra}
    " || missing=$((missing + 1))
}

check_image specproc ""
check_image specproc-studio "
        test -x /opt/astroai/bin/dsh && echo 'PASS: dsh' || { echo 'FAIL: dsh missing'; exit 1; }
        test -f /opt/ghostty-web/server.mjs && echo 'PASS: ghostty-web' || { echo 'FAIL: ghostty-web missing'; exit 1; }
        jupyter kernelspec list 2>/dev/null | grep -q specproc && echo 'PASS: specproc jupyter kernel' || { echo 'FAIL: specproc jupyter kernel not registered'; exit 1; }
        marimo_bin=\$(readlink -f \"\$(command -v marimo)\")
        case \"\${marimo_bin}\" in
          /opt/astroai/venv/specproc/*) echo 'PASS: marimo is specproc venv' ;;
          *) echo \"FAIL: marimo is \${marimo_bin}\"; exit 1 ;;
        esac
"

if [[ "${missing}" -ne 0 ]]; then
    echo "${missing} specproc image(s) failed" >&2
    exit 1
fi
echo "specproc family local smoke passed (specproc, specproc-studio)"
