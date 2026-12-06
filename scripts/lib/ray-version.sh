#!/usr/bin/bash
# Resolve RAY_VERSION_EXPECTED from env, build stamp, or installed package,
# and the cluster-name rule shared with canfar-lab.
# Sourced by startup-ray-manager.sh and ray-head-start.sh: shell options only
# when run directly.

# *raw* as a valid cluster name, as canfar-lab's safe_cluster_name does:
# lowercase letters and digits, letter first, at most 20 characters
# ("mgr-u4n3gbxq" -> "mgru4n3gbxq"). canfar-lab names autoscaler workers
# ray-as-<name>-... after this form, so the manager's GC and status file must
# use it too. Valid names come back unchanged.
ray_safe_cluster_name() {
    local name="${1,,}"
    name="${name//[^a-z0-9]/}"
    while [[ "${name}" == [0-9]* ]]; do name="${name#?}"; done
    name="${name:0:20}"
    printf '%s\n' "${name:-default}"
}

ray_version_expected() {
    if [[ -n "${RAY_VERSION_EXPECTED:-}" ]]; then
        printf '%s\n' "${RAY_VERSION_EXPECTED}"
        return 0
    fi
    if [[ -f /opt/astroai/ray-version.txt ]]; then
        tr -d '[:space:]' </opt/astroai/ray-version.txt
        return 0
    fi
    local py="${RAY_PYTHON:-${ASTROAI_RAY_VENV:-/opt/canfar}/bin/python}"
    "${py}" -c 'import ray; print(ray.__version__)'
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
    ray_version_expected
fi
