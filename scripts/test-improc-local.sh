#!/usr/bin/env bash
# Local smoke for the improc image family:
#   images.canfar.net/astroai/improc:<tag>
#   images.canfar.net/astroai/improc-studio:<tag>   (studio; improc is the default Python)
set -euo pipefail

TAG="${1:-${BUILD_TAG:-local}}"
REGISTRY="${REGISTRY:-images.canfar.net}"
OWNER="${OWNER:-astroai}"

check_image() {
    local name="$1"
    local extra="$2"  # image-specific check (empty for improc)
    local image="${REGISTRY}/${OWNER}/${name}:${TAG}"
    echo "Testing ${image}"
    docker run --rm --entrypoint bash "${image}" -lc "
    source /etc/profile.d/astroai.sh 2>/dev/null || true
    source /etc/profile.d/improc.sh
    set -euo pipefail
    missing=0
    for c in \\
      source-extractor sextractor swarp psfex scamp stiff missfits \\
      fitscut fitspng fitsverify weightwatcher montage \\
      galfit imfit pqrs topcat stilts fits2idia imcore \\
      astconvertt astnoisechisel h5dump maximask maxitrack sky skymaker stuff \
      torchfits torchsky torchregress-health weightmask weightmask-reconstruct-sky xmatcher; do
      if ! command -v \"\$c\" >/dev/null; then
        echo \"FAIL: missing \$c\"
        missing=\$((missing + 1))
      else
        echo \"PASS: \$c -> \$(command -v \"\$c\")\"
      fi
    done
    if ! command -v sourcextractor++ >/dev/null && ! command -v sourcextractor >/dev/null; then
      echo \"FAIL: sourcextractor++\"
      missing=\$((missing + 1))
    else
      echo \"PASS: sourcextractor++\"
    fi
    if [[ -e /opt/astroai/conda ]]; then
      echo \"FAIL: /opt/astroai/conda\"
      missing=\$((missing + 1))
    fi
    if ! sky -v >/dev/null; then
      echo \"FAIL: sky -v\"
      missing=\$((missing + 1))
    else
      echo \"PASS: sky -v\"
    fi
    if ! timeout 180 sourcextractor++ --version >/dev/null; then
      echo \"FAIL: sourcextractor++ --version\"
      missing=\$((missing + 1))
    else
      echo \"PASS: sourcextractor++ --version\"
    fi
    assert-image-python /opt/astroai/venv/improc/bin/python
    /opt/astroai/venv/improc/bin/python /opt/astroai/check-improc-python.py
    /opt/astroai/venv/improc/bin/python -c \"import ccdproc, photutils, xmatcher, galsim, piff, astroscrappy, lacosmic, sfft, zogyp, healpy, healsparse, mocpy, hpgeom, scarlet, scarlet2, twirl, skimage, astroquery, cv2, petrofit, montage_wrapper, galight, lenstronomy, tractor, torch, torchfits, torchsky, torchregress, tensorflow, maximask_and_maxitrack, weightmask, ngmix, sourcextractor; assert '+cu' in torch.__version__, torch.__version__; print('PASS: improc python imports')\"
    # Ray worker image: Ray at the stamp's version in the improc venv (and the
    # same in /opt/canfar for canfar-lab), worker scripts at the ray-worker paths.
    want=\$(tr -d '[:space:]' </opt/astroai/ray-version.txt)
    if [[ \"\${ASTROAI_RAY_VENV:-}\" == /opt/astroai/venv/improc && -x /opt/astroai/bin/start-ray-worker.sh \\
          && -x /opt/astroai/bin/ray-network-probe.sh && -r /opt/astroai/lib/ray-version.sh ]] \\
       && [[ \"\$(/opt/astroai/venv/improc/bin/python -c 'import ray; print(ray.__version__)')\" == \"\${want}\" ]] \\
       && [[ \"\$(/opt/canfar/bin/python -c 'import ray; print(ray.__version__)')\" == \"\${want}\" ]]; then
      echo \"PASS: Ray \${want} worker in the improc venv\"
    else
      echo \"FAIL: Ray worker (ASTROAI_RAY_VENV=\${ASTROAI_RAY_VENV:-}, stamp \${want})\"
      missing=\$((missing + 1))
    fi
    ${extra}
    exit \"\$missing\"
    "
    echo "smoke passed for ${image}"
}

check_image improc ""

# Headless: no profile, a uid without a passwd entry. python3 must be the venv.
docker run --rm -u 54321:54321 -e HOME=/tmp "${REGISTRY}/${OWNER}/improc:${TAG}" \
    python3 -c "import astropy, photutils, torch, torchfits, xmatcher; print('PASS: headless python3 is the improc venv')"

# IRAF the way a CANFAR user meets it: a uid with no passwd entry, HOME on a
# mounted volume (like /arc/home), a scratch volume where the profile points
# TMPDIR at a folder nobody created yet, and a login shell.
check_iraf() {
    local name="$1"
    local image="${REGISTRY}/${OWNER}/${name}:${TAG}"
    echo "Testing IRAF in ${image}"
    docker run --rm --entrypoint bash -u 54321:54321 \
        -e HOME=/arc/home/tester -e USER=tester \
        --tmpfs /arc/home/tester:uid=54321,gid=54321 \
        --tmpfs /scratch:uid=54321,gid=54321 \
        "${image}" -lc '
    set -uo pipefail
    [[ -d "${TMPDIR:-/tmp}" && -w "${TMPDIR:-/tmp}" ]] \
      || { echo "FAIL: login TMPDIR ${TMPDIR:-} is not a writable dir"; exit 1; }
    echo "PASS: login TMPDIR ${TMPDIR:-unset}"
    cd "${HOME}"
    for c in cl ecl; do
      out="$(printf "imstat dev\$pix\nlogout\n" | timeout -k 5 120 "${c}" 2>&1)"
      if grep -aq "dev\\\$pix" <<<"${out}" && ! grep -aqE "ERROR|Fatal|CL dies|PANIC" <<<"${out}"; then
        echo "PASS: IRAF ${c} (imstat dev\$pix)"
      else
        echo "FAIL: IRAF ${c}"; tr -cd "\11\12\40-\176" <<<"${out}" | tail -15; exit 1
      fi
    done
    # A stale TMPDIR (e.g. inherited from another session) must not break the CL.
    out="$(printf "logout\n" | TMPDIR=/scratch/gone/tmp timeout -k 5 120 cl 2>&1)"
    if grep -aqE "ERROR|Fatal|CL dies" <<<"${out}"; then
      echo "FAIL: IRAF cl with a missing TMPDIR"; exit 1
    fi
    echo "PASS: IRAF cl with a missing TMPDIR"
    test -d "${HOME}/.iraf/uparm" && echo "PASS: ~/.iraf/uparm" || { echo "FAIL: ~/.iraf/uparm"; exit 1; }
    '
    echo "IRAF smoke passed for ${image}"
}

check_iraf improc

# improc-studio: studio on improc. Default Jupyter kernel and marimo use the science venv.
check_image improc-studio "
    test -x /opt/astroai/bin/dsh && echo 'PASS: dsh' || { echo 'FAIL: dsh missing'; missing=\$((missing + 1)); }
    test -f /opt/ghostty-web/server.mjs && echo 'PASS: ghostty-web' || { echo 'FAIL: ghostty-web missing'; missing=\$((missing + 1)); }
    jupyter kernelspec list 2>/dev/null | grep -q improc && echo 'PASS: improc jupyter kernel' || { echo 'FAIL: improc jupyter kernel not registered'; missing=\$((missing + 1)); }
    marimo_bin=\$(readlink -f \"\$(command -v marimo)\")
    case \"\${marimo_bin}\" in
      /opt/astroai/venv/improc/*) echo 'PASS: marimo is improc venv' ;;
      *) echo \"FAIL: marimo is \${marimo_bin}\"; missing=\$((missing + 1)) ;;
    esac
"

check_iraf improc-studio

echo "improc family local smoke passed (improc, improc-studio)"
