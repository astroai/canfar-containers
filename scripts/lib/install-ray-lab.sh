#!/usr/bin/env bash
# Make a Ray venv cluster-ready: canfar-lab (an unreleased wheel when given)
# within the bounds of config/ray-lab.txt, then the build-time checks.
#
#   install-ray-lab.sh [--wheel-only] <venv> <ray-lab.txt> [wheel-dir]
#
# Used by ray-worker and ray-manager (venv /opt/canfar, from base), and by
# base with --wheel-only (session images float canfar-lab; only the optional
# wheel goes in, no bounds). Ray is already in the venv (install-ray-venv.sh);
# this only asserts its version matches the stamp. Files it adds are a+rwX
# like the rest of /opt/canfar (no chmod -R: that would copy the whole venv
# into a new layer).
set -euo pipefail

wheel_only=0
if [[ "${1:-}" == "--wheel-only" ]]; then
    wheel_only=1
    shift
fi

venv="${1:?venv, e.g. /opt/canfar}"
bounds="${2:?path to ray-lab.txt}"
wheel_dir="${3:-}"
py="${venv}/bin/python"

in_bounds() {
    "${py}" - "${bounds}" <<'PY'
import sys
from importlib.metadata import version

from packaging.requirements import Requirement

for line in open(sys.argv[1], encoding="utf-8"):
    line = line.split("#", 1)[0].strip()
    if not line:
        continue
    req = Requirement(line)
    got = version(req.name)
    if not req.specifier.contains(got, prereleases=True):
        print(f"{req.name} {got} is outside {req.specifier}", file=sys.stderr)
        sys.exit(1)
PY
}

marker="$(mktemp)"
trap 'rm -f "${marker}"' EXIT
touch -d '-1 second' "${marker}"

wheels=()
if [[ -n "${wheel_dir}" && -d "${wheel_dir}" ]]; then
    shopt -s nullglob
    wheels=("${wheel_dir}"/canfar_lab-*.whl)
    shopt -u nullglob
fi
installed="$("${py}" -c 'from importlib.metadata import version; print(version("canfar-lab"))' 2>/dev/null || true)"
if (( ${#wheels[@]} == 1 )); then
    # Same version already in the venv (base took the wheel): nothing to add.
    wheel_version="$(basename "${wheels[0]}" | cut -d- -f2)"
    [[ "${wheel_version}" == "${installed}" ]] && wheels=()
fi
if (( ${#wheels[@]} )); then
    uv pip install --python "${venv}" --upgrade "${wheels[@]}" "canfar>=1.6,<2" \
        || { echo "could not install the canfar-lab wheel(s) from ${wheel_dir}" >&2; exit 1; }
elif (( ! wheel_only )) && ! in_bounds; then
    uv pip install --python "${venv}" -r "${bounds}"
fi
(( wheel_only )) || in_bounds
find "${venv}" -cnewer "${marker}" -exec chmod a+rwX {} + 2>/dev/null || true

want="$(tr -d '[:space:]' </opt/astroai/ray-version.txt)"
got="$("${py}" -c 'import ray; print(ray.__version__)')"
[[ "${got}" == "${want}" ]] || { echo "ray ${got} in ${venv}, stamp says ${want}" >&2; exit 1; }
"${venv}/bin/canfar-lab" --version
echo "canfar-lab $("${py}" -c 'from importlib.metadata import version; print(version("canfar-lab"))'), ray ${got} in ${venv}"
uv cache clean >/dev/null 2>&1 || true
