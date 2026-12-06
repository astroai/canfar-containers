#!/bin/bash -e
# Skaha entrypoint — Ray head + manager UI on port 5000.

set -o pipefail

export ASTROAI_SESSION_KIND="${ASTROAI_SESSION_KIND:-ray-manager}"

if [[ -f /opt/astroai/lib/astroai-env-common.sh ]]; then
    # shellcheck disable=SC1091
    source /opt/astroai/lib/astroai-env-common.sh
fi
if ! declare -F astroai_boot_log >/dev/null 2>&1; then
    astroai_boot_log() { echo "[astroai-boot] $*" >&2 || true; }
fi
trap 'astroai_boot_log "ray-manager:ERR line=${LINENO} rc=$? cmd=${BASH_COMMAND}"' ERR

astroai_boot_log "ray-manager:start"

if [[ -f /etc/profile.d/astroai.sh ]]; then
    # shellcheck disable=SC1091
    source /etc/profile.d/astroai.sh
fi

lab_cli="${ASTROAI_BIN:-${ASTROAI_RAY_VENV:-/opt/canfar}/bin/canfar-lab}"
[[ -x "${lab_cli}" ]] || lab_cli="$(command -v canfar-lab || true)"

# F10: the manager and its autoscaler read a private copy of the user's
# ~/.canfar/config.yaml (refreshed when the shared one changes) and never
# write the shared file, so the user's other sessions are not affected.
# The copy lives on this pod's /scratch, not on /arc.
export CANFAR_LAB_PRIVATE_CONFIG_DIR="${CANFAR_LAB_PRIVATE_CONFIG_DIR:-${SCRATCH:-/scratch}/.canfar-lab-manager/.canfar}"
mkdir -p "${CANFAR_LAB_PRIVATE_CONFIG_DIR}"
chmod 700 "${CANFAR_LAB_PRIVATE_CONFIG_DIR}"
if [[ -f "${HOME}/.canfar/config.yaml" ]]; then
    install -m 600 "${HOME}/.canfar/config.yaml" "${CANFAR_LAB_PRIVATE_CONFIG_DIR}/config.yaml"
fi

# Cluster settings come from the per-user cluster config on /arc
# (~/.canfar/lab/ray/clusters/<name>/cluster.json, written by
# `canfar lab cluster start`). Skaha does not pass -e env to contributed
# sessions, so the manager reads the file. An old
# ~/.config/canfar/lab/ray-manager.env is converted once.
legacy_env="${HOME}/.config/canfar/lab/ray-manager.env"
if [[ -n "${lab_cli}" ]] && env_lines="$("${lab_cli}" autoscaler manager-env --legacy-env "${legacy_env}" 2>/dev/null)"; then
    while IFS= read -r line; do
        [[ "${line}" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] && export "${line?}"
    done <<< "${env_lines}"
    astroai_boot_log "ray-manager:cluster-config autoscaling=${RAY_AUTOSCALING_ENABLED:-0} v2=${RAY_enable_autoscaler_v2:-0}"
elif [[ -f "${legacy_env}" ]]; then
    set -a
    # shellcheck disable=SC1090
    source "${legacy_env}"
    set +a
fi

export RAY_MANAGER_MODE="${RAY_MANAGER_MODE:-contributed}"
# shellcheck disable=SC1091
source /opt/astroai/lib/ray-version.sh
export RAY_CLUSTER_ID="${RAY_CLUSTER_ID:-}"
# Skaha sets skaha_sessionid in every session, headless included
# (launch-headless.yaml); empty only outside Skaha (local tests).
_sid="${skaha_sessionid:-${SKAHA_SESSIONID:-}}"
if [[ -z "${RAY_CLUSTER_ID}" ]]; then
    # No cluster config: bind state to this manager session so /arc/home does
    # not reuse another pod's leftovers.
    if [[ -n "${_sid}" ]]; then
        export RAY_CLUSTER_ID="mgr-${_sid}"
    else
        export RAY_CLUSTER_ID="default"
    fi
fi
# Letters and digits only (mgr-<session> -> mgr<session>): canfar-lab names
# the autoscaler workers after this form, and the manager's GC and status
# view look them up by RAY_CLUSTER_ID.
RAY_CLUSTER_ID="$(ray_safe_cluster_name "${RAY_CLUSTER_ID}")"
export RAY_CLUSTER_ID
export RAY_DASHBOARD_PORT="${RAY_DASHBOARD_PORT:-8265}"
if [[ "${RAY_MANAGER_MODE}" == "headless" ]]; then
    # Headless: no Skaha proxy in front; other sessions of the user reach the
    # head pod directly (token auth guards the dashboard and Jobs API).
    export RAY_DASHBOARD_HOST="${RAY_DASHBOARD_HOST:-0.0.0.0}"
fi
# Jobs / Dashboard API is local to this pod — RayExecutor() reads this.
export CANFAR_RAY_JOBS_ADDRESS="${CANFAR_RAY_JOBS_ADDRESS:-http://127.0.0.1:${RAY_DASHBOARD_PORT}}"
export RAY_DASHBOARD_LOCAL_URL="${RAY_DASHBOARD_LOCAL_URL:-http://127.0.0.1:${RAY_DASHBOARD_PORT}}"
RAY_VERSION_EXPECTED="$(ray_version_expected)"
export RAY_VERSION_EXPECTED
export RAY_HEAD_PORT="${RAY_HEAD_PORT:-6379}"
export RAY_IMAGE_TAG="${RAY_IMAGE_TAG:-${BUILD_TAG:-${TAG:-local}}}"
export RAY_NODE_IP_ADDRESS="${RAY_NODE_IP_ADDRESS:-$(hostname -i | awk '{print $1}')}"

# Token auth (P0): every Ray process of this cluster (head, workers, drivers,
# Jobs/dashboard clients) presents the token in ~/.ray/auth_token. It is
# generated once per user at 0600 in a 0700 directory and never put in
# session env or args; workers get only its path.
export RAY_AUTH_MODE="${RAY_AUTH_MODE:-token}"
if [[ "${RAY_AUTH_MODE}" == "token" ]]; then
    export RAY_AUTH_TOKEN_PATH="${RAY_AUTH_TOKEN_PATH:-${HOME}/.ray/auth_token}"
    mkdir -p "$(dirname "${RAY_AUTH_TOKEN_PATH}")"
    chmod 700 "$(dirname "${RAY_AUTH_TOKEN_PATH}")"
    if [[ ! -s "${RAY_AUTH_TOKEN_PATH}" ]]; then
        RAY_BIN="${RAY_BIN:-${ASTROAI_RAY_VENV:-/opt/canfar}/bin/ray}"
        ( umask 077; "${RAY_BIN}" get-auth-token --generate >/dev/null 2>&1 ) || true
        if [[ ! -s "${RAY_AUTH_TOKEN_PATH}" && -s "${HOME}/.ray/auth_token" ]]; then
            install -m 600 "${HOME}/.ray/auth_token" "${RAY_AUTH_TOKEN_PATH}"
        fi
        if [[ ! -s "${RAY_AUTH_TOKEN_PATH}" ]]; then
            ( umask 077; python3 -c 'import secrets; print(secrets.token_hex(32))' > "${RAY_AUTH_TOKEN_PATH}" )
        fi
    fi
    chmod 600 "${RAY_AUTH_TOKEN_PATH}"
    astroai_boot_log "ray-manager:auth=token"
fi

state_dir="${HOME}/.canfar/lab/ray/clusters/${RAY_CLUSTER_ID}"
mkdir -p "${state_dir}"
export RAY_MANAGER_HEARTBEAT_PATH="${state_dir}/manager-heartbeat"
touch "${RAY_MANAGER_HEARTBEAT_PATH}"

(while true; do touch "${RAY_MANAGER_HEARTBEAT_PATH}"; sleep 5; done) &

# Where clients find this head (headless managers have no connect URL).
head_tmp="${state_dir}/head.json.tmp"
printf '{"session_id": "%s", "ip": "%s", "port": %s, "dashboard_port": %s, "manager_port": 5000, "mode": "%s", "started": %s}\n' \
    "${_sid}" "${RAY_NODE_IP_ADDRESS}" "${RAY_HEAD_PORT}" "${RAY_DASHBOARD_PORT}" \
    "${RAY_MANAGER_MODE}" "$(date +%s)" > "${head_tmp}" && mv "${head_tmp}" "${state_dir}/head.json"

astroai_boot_log "ray-manager:cluster=${RAY_CLUSTER_ID} jobs=${CANFAR_RAY_JOBS_ADDRESS}"
echo "CANFAR Ray Manager starting (cluster ${RAY_CLUSTER_ID})"
trap - ERR
astroai_boot_log "exec uvicorn :5000"
exec "${ASTROAI_RAY_VENV:-/opt/canfar}/bin/python" -m uvicorn app:app --host 0.0.0.0 --port 5000 --app-dir /opt/astroai/ray-manager
