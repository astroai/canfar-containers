#!/usr/bin/env bash
# Host checks for the session shell scripts (no Docker): common-init under
# bash -e with a full/read-only home, USER for a uid without a passwd entry,
# science venv ahead of /opt/canfar/bin, and specproc caches without /scratch.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'chmod -R u+w "${TMP}" 2>/dev/null || true; rm -rf "${TMP}"' EXIT
fails=0
pass() { echo "PASS: $*"; }
fail() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }

# A canfar-lab stub: env export prints nothing, everything else succeeds.
mkdir -p "${TMP}/bin"
printf '#!/bin/sh\nexit 0\n' >"${TMP}/bin/canfar-lab"
chmod +x "${TMP}/bin/canfar-lab"

# --- 1. common-init with a read-only ~/.canfar/lab (full /arc quota) --------
if [[ "$(id -u)" != 0 ]]; then
    home="${TMP}/home-ro"
    mkdir -p "${home}/.canfar/lab" "${TMP}/src" "${TMP}/scratch"
    chmod 555 "${home}/.canfar/lab" "${home}"
    if out="$(env -i PATH="${TMP}/bin:/usr/bin:/bin" HOME="${home}" WORK="${TMP}/src" \
        SCRATCH="${TMP}/scratch" bash -ec "source '${ROOT}/scripts/common-init.sh'; echo reached-end" 2>&1)" \
        && [[ "${out}" == *reached-end* ]]; then
        pass "common-init survives a read-only ~/.canfar/lab under bash -e"
    else
        fail "common-init ended the session on a read-only home: ${out}"
    fi
    chmod 755 "${home}" "${home}/.canfar/lab"
else
    echo "SKIP: read-only home check (running as root)"
fi

# --- 2. astroai_ensure_user -------------------------------------------------
# shellcheck disable=SC2016
got="$(env -u USER -u LOGNAME HOME=/arc/home/alice bash -c \
    'source "$1"; astroai_ensure_user; echo "${USER}/${LOGNAME}"' _ "${ROOT}/scripts/lib/astroai-env-common.sh")"
[[ "${got}" == alice/alice ]] && pass "USER from /arc/home/<name>" || fail "USER from home: got ${got}"
# shellcheck disable=SC2016
got="$(USER=bob env -u LOGNAME bash -c \
    'source "$1"; astroai_ensure_user; echo "${USER}/${LOGNAME}"' _ "${ROOT}/scripts/lib/astroai-env-common.sh")"
[[ "${got}" == bob/bob ]] && pass "LOGNAME follows USER" || fail "LOGNAME: got ${got}"

# A uid without a passwd entry and no USER: `id -un` prints the uid and fails.
mkdir -p "${TMP}/noname"
printf '#!/bin/sh\ncase "$1" in -un) echo 54321; exit 1;; -u) echo 54321;; esac\n' >"${TMP}/noname/id"
chmod +x "${TMP}/noname/id"
# shellcheck disable=SC2016
got="$(env -i PATH="${TMP}/noname:/usr/bin:/bin" HOME=/tmp bash -c \
    'source "$1"; astroai_user_name; astroai_ensure_user; echo "${USER}"' _ "${ROOT}/scripts/lib/astroai-env-common.sh")"
[[ "${got}" == $'uid54321\nuid54321' ]] && pass "passwd-less uid: one-line name" \
    || fail "passwd-less uid name: $(printf %q "${got}")"
# shellcheck disable=SC2016
got="$(env -i PATH=/usr/bin:/bin SCRATCH=/nonexistent TMPDIR=/also-missing bash -c \
    'source "$1"; astroai_session_state_root' _ "${ROOT}/scripts/lib/astroai-env-common.sh")"
[[ "${got}" == /scratch || "${got}" == /tmp ]] && pass "state root skips missing dirs" \
    || fail "state root: ${got}"
for s in startup-studio startup-openscience; do
    if grep -q 'id -un 2>/dev/null || echo' "${ROOT}/scripts/${s}.sh"; then
        fail "${s}.sh builds a name from \$(id -un || echo ...)"
    fi
done

# --- 3. PATH order: platform pair, then science venv ahead of it ------------
base_path="/usr/local/bin:/usr/bin:/bin:/opt/canfar/bin"
# shellcheck disable=SC2016
got="$(env -i PATH="${base_path}" HOME="${TMP}" bash -c \
    'source "$1"; p1="${PATH}"; source "$1"; [[ "${PATH}" == "${p1}" ]] || echo "re-source changed PATH"; echo "${PATH}"' \
    _ "${ROOT}/scripts/astroai-profile.sh" 2>/dev/null | tail -1)"
[[ "${got}" == /opt/canfar/bin:/opt/astroai/bin:* ]] \
    && pass "astroai.sh prepends the platform pair over base's appended /opt/canfar/bin" \
    || fail "astroai.sh PATH: ${got}"

venv="${TMP}/venv/bin"
mkdir -p "${venv}"
for prof in improc specproc; do
    fn="$(sed -n "/^_${prof}_prepend() {/,/^}/p" "${ROOT}/scripts/${prof}-profile.sh")"
    [[ -n "${fn}" ]] || { fail "${prof}: no _${prof}_prepend"; continue; }
    check() {  # $1 = start PATH, $2 = expected prefix, $3 = label
        local out
        # shellcheck disable=SC2016
        out="$(env -i PATH="$1" bash -c "${fn}"'
            _'"${prof}"'_prepend "$1"; echo "${PATH}"' _ "${venv}")"
        [[ "${out}" == "$2"* ]] && pass "${prof}: $3" || fail "${prof}: $3: ${out}"
    }
    # Image ENV has the venv first; astroai.sh then put the platform pair ahead.
    check "/opt/canfar/bin:/opt/astroai/bin:${venv}:/usr/bin:/bin" \
        "${venv}:/opt/canfar/bin:/opt/astroai/bin:/usr/bin" "venv moved ahead of /opt/canfar/bin"
    # A login shell (PATH reset) gets the venv prepended.
    check "/opt/canfar/bin:/opt/astroai/bin:/usr/bin:/bin" "${venv}:/opt/canfar/bin" "venv prepended"
    # A pixi shell / activated venv stays first in a nested shell.
    check "/proj/.venv/bin:${venv}:/opt/canfar/bin:/opt/astroai/bin:/usr/bin" \
        "/proj/.venv/bin:${venv}:/opt/canfar/bin" "activated env stays first"
done

# --- 4. specproc caches when /scratch is not there --------------------------
# shellcheck disable=SC2016
got="$(env -i PATH=/usr/bin:/bin HOME="${TMP}" SCRATCH=/nonexistent-scratch TMPDIR="${TMP}" bash -c \
    'source "$1"; echo "${JULIA_DEPOT_PATH}|${PAYNE_ZERO_NUMBA_CACHE_DIR}"' _ "${ROOT}/scripts/specproc-profile.sh")"
[[ "${got}" == "${TMP}/julia-compile:/opt/astroai/julia/depot|${TMP}/payne-zero/"* ]] \
    && pass "specproc caches fall back to TMPDIR without /scratch" \
    || fail "specproc caches: ${got}"

if (( fails )); then
    echo "${fails} session shell check(s) failed" >&2
    exit 1
fi
echo "PASS: session shell checks"
