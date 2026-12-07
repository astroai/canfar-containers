#!/usr/bin/env bash
# Install Ray into an existing venv from config/ray-deps.txt and stamp the version.
# Used by base (/opt/canfar, which ray-worker and ray-manager run from) and by
# the improc and specproc science venvs (Ray worker images), so every node
# shares one pin.
#
# RAY_VENV_PROTECT="torch numpy ...": packages Ray must not change. Into a
# science venv Ray only adds packages: the build fails when it would change the
# version of a protected one, or add a `uv pip check` problem the venv did not
# already have.
set -euo pipefail

venv="${1:?venv path, e.g. /opt/canfar}"
deps="${2:?path to ray-deps.txt}"
py="${venv}/bin/python"
stamp="${3:-/opt/astroai/ray-version.txt}"
protect="${RAY_VENV_PROTECT:-}"

test -x "${py}"
test -f "${deps}"

# Exact pin line required (cluster ABI). Reject a floating "ray[default]".
# Use sed (not ${var#ray[default]==}) — bash treats […] as a character class.
want="$(sed -n 's/^ray\[default\]==\([0-9][^[:space:]]*\)$/\1/p' "${deps}" | head -1 || true)"
if [[ -z "${want}" ]]; then
    echo "ERROR: ${deps} must contain an exact pin like: ray[default]==2.61.0" >&2
    exit 1
fi

# Lower-cased "name==version" / "name @ url" lines, and the pip check problems.
freeze() { uv pip freeze --python "${venv}" | tr '[:upper:]_' '[:lower:]-' | sort; }
problems() { { uv pip check --python "${venv}" 2>&1 || true; } | grep -E '^ *The package' | sort || true; }

if [[ -n "${protect}" ]]; then
    before="$(freeze)"
    check_before="$(problems)"
fi

uv pip install --python "${venv}" -r "${deps}"

if [[ -n "${protect}" ]]; then
    after="$(freeze)"
    changed="$(comm -23 <(printf '%s\n' "${before}") <(printf '%s\n' "${after}"))"
    if [[ -n "${changed}" ]]; then
        echo "Ray changed these packages in ${venv} (old versions):"
        sed 's/^/  /' <<<"${changed}"
    fi
    bad=0
    for p in ${protect}; do
        p="$(tr '[:upper:]_' '[:lower:]-' <<<"${p}")"
        if grep -qE "^${p}(==| @ )" <<<"${changed}"; then
            echo "ERROR: installing Ray changed protected package ${p} in ${venv}:" >&2
            grep -E "^${p}(==| @ )" <<<"${after}" | sed 's/^/  now /' >&2
            bad=1
        fi
    done
    new_problems="$(comm -13 <(printf '%s\n' "${check_before}") <(problems))"
    if [[ -n "${new_problems}" ]]; then
        echo "ERROR: installing Ray broke dependencies in ${venv}:" >&2
        printf '%s\n' "${new_problems}" >&2
        bad=1
    fi
    (( bad == 0 )) || exit 1
fi

got="$("${py}" -c 'import ray; print(ray.__version__)')"
if [[ "${got}" != "${want}" ]]; then
    echo "ERROR: installed ray==${got} but ${deps} pins ${want}" >&2
    exit 1
fi
printf '%s\n' "${got}" >"${stamp}"
chmod a+r "${stamp}"
echo "ray ${got} → ${stamp}"
