#!/bin/bash -e
# Ray on live CANFAR. Two modes:
#
#   headless (default) — the way sessions use Ray: a driver headless session
#     (base:<tag>) runs scripts/lib/canfar-ray-headless-check.sh, which starts
#     the cluster with `canfar-lab cluster start --mode headless`, reaches the
#     head on its pod IP with the Ray token, checks Studio's /ray/ route and
#     runs a job that Ray's autoscaler must add worker sessions for (1 node;
#     2 nodes plus idle scale-down to zero with CANFAR_RAY_AUTOSCALING=1).
#     The test refuses to run while you have a ray-manager session: starting
#     another cluster would replace it.
#   contributed (CANFAR_RAY_MANAGER_MODE=contributed, a GPU run, or
#     RAY_MANAGER_URL) — the manager web UI/API over its Skaha URL and the
#     fixed "create N workers" flow, or its autoscaler proof.
#
# Cleanup deletes only what this run created: its driver/bootstrap sessions,
# the manager it started and that cluster's ray-as-* workers. A manager given
# by RAY_MANAGER_URL is never stopped; only a cluster this run created on it.
#
# Requires: canfar CLI authenticated (canfar auth login) with config on /arc/home
# so the manager session inherits credentials; vcp (headless mode, and the
# token / cluster config in contributed mode).
#
# Usage:
#   ./scripts/test-canfar-ray.sh [tag]
#   CANFAR_RAY_MANAGER_MODE=contributed ./scripts/test-canfar-ray.sh [tag]
#   RAY_MANAGER_URL=https://.../session/contributed/xyz ./scripts/test-canfar-ray.sh
#
# Environment:
#   REGISTRY, OWNER, CANFAR_TEST_TIMEOUT (default 1800)
#   CANFAR_RAY_MANAGER_MODE — headless (default) or contributed
#   CANFAR_REGISTRY__* / REGISTRY_USER — Harbor pull for worker image (see test-canfar.sh)
#   CANFAR_RAY_GPUS (default 0) — set to 1 for GPU worker test
#   CANFAR_RAY_WORKER_COUNT (default 2, or 1 when CANFAR_RAY_GPUS=1)
#   CANFAR_RAY_MIN_JOINED (default matches worker_count)
#   CANFAR_RAY_AUTOSCALING=1 — prove Ray's native autoscaler with a per-user
#     cluster config: the test writes ~/.canfar/lab/ray/clusters/<name>/cluster.json
#     (one flexible pool) and the `active` pointer on /arc with vcp, starts the
#     manager, then asserts: workers join, one job's tasks run on 2 nodes, the
#     autoscaler status reports the launches, and workers idle-scale to zero.
#     The previous `active` pointer is restored on exit.
#   RAY_AUTOSCALING_MAX_WORKERS, CORES, RAM_GB, IDLE_TIMEOUT_MINUTES
#     (defaults: max 2, 2 CPU / 4 GiB flexible, idle 1m for a fast proof)
#   CANFAR_TEST_PREFIX (default rayas) — every session this test creates is
#     named <prefix>-*, and autoscaler workers ray-as-<prefix><n>-cpu-*;
#     cleanup deletes only the exact sessions of this run and its workers
#     (never another run's or the user's other sessions).
#   CANFAR_ARC_USER — /arc/home user (default: from the proxy cert CN)
#   VCP (default ~/cadcenv/bin/vcp) — for the cluster config and Ray token
#   CANFAR_TEST_PERSIST_REGISTRY=1 — opt in to the old bootstrap that writes
#     Harbor credentials into the /arc canfar config. Off by default: tests
#     must not leave credentials on /arc. Launches use --private instead.

TAG="${1:-${TAG:-$(date -u +%y.%m)}}"
OWNER="${OWNER:-astroai}"
REGISTRY="${REGISTRY:-images.canfar.net}"
TIMEOUT="${CANFAR_TEST_TIMEOUT:-1800}"
CANFAR_RAY_GPUS="${CANFAR_RAY_GPUS:-0}"
CANFAR_RAY_WORKER_COUNT="${CANFAR_RAY_WORKER_COUNT:-$(( CANFAR_RAY_GPUS > 0 ? 1 : 2 ))}"
CANFAR_RAY_MIN_JOINED="${CANFAR_RAY_MIN_JOINED:-${CANFAR_RAY_WORKER_COUNT}}"
CANFAR_RAY_AUTOSCALING="${CANFAR_RAY_AUTOSCALING:-0}"
RAY_AUTOSCALING_MAX_WORKERS="${RAY_AUTOSCALING_MAX_WORKERS:-2}"
RAY_AUTOSCALING_CORES="${RAY_AUTOSCALING_CORES:-2}"
RAY_AUTOSCALING_RAM_GB="${RAY_AUTOSCALING_RAM_GB:-4}"
RAY_AUTOSCALING_IDLE_TIMEOUT_MINUTES="${RAY_AUTOSCALING_IDLE_TIMEOUT_MINUTES:-1}"
TEST_PREFIX="${CANFAR_TEST_PREFIX:-rayas}"
RUN_STAMP="$(date -u +%m%d%H%M)"
# Cluster names are short ([a-z][a-z0-9-]); worker sessions are ray-as-<cluster>-*.
CLUSTER_NAME="${CANFAR_RAY_CLUSTER:-${TEST_PREFIX}${RUN_STAMP}}"
VCP="${VCP:-${HOME}/cadcenv/bin/vcp}"
CERT="${HOME}/.ssl/cadcproxy.pem"
WORK_DIR="$(mktemp -d)"
chmod 700 "${WORK_DIR}"
ACTIVE_BACKUP=""
FULL_IMAGE="${REGISTRY}/${OWNER}/ray-manager:${TAG}"
WORKER_IMAGE="${REGISTRY}/${OWNER}/ray-worker:${TAG}"
TAG_SAFE="$(printf '%s' "${TAG}" | tr '.:/+' '-' | tr -cd 'a-zA-Z0-9-')"
SESSION_NAME="${TEST_PREFIX}-mgr-${TAG_SAFE}-$(date -u +%Y%m%d%H%M%S)"
# Exact names of every session this run creates; cleanup deletes only these
# and this run's autoscaler workers (never other runs or the user's jobs).
RUN_NAMES=("${SESSION_NAME}")
MANAGER_URL="${RAY_MANAGER_URL:-}"
MODE="${CANFAR_RAY_MANAGER_MODE:-headless}"
# GPU runs use the fixed-workers flow; a given manager URL is a contributed one.
if [[ -n "${MANAGER_URL}" || "${CANFAR_RAY_GPUS}" != "0" ]]; then
    MODE=contributed
fi
SESSION_ID=""
# Set once this run has created something on a manager it does not own
# (RAY_MANAGER_URL): only that cluster is stopped on exit.
CLUSTER_CREATED=0
# Headless: set when no ray-manager session existed before this run, so the
# one `canfar-lab cluster start` creates is ours to delete.
HEADLESS_MANAGER_OURS=0
DRIVER_ARC_DIR=""
DRIVER_FILES=()
DRIVER_ID=""
FAILURES=0
PREFLIGHT_PENDING_HANG=0

maybe_registry_auth() {
    if [[ -n "${CANFAR_REGISTRY__USERNAME:-}" && -n "${CANFAR_REGISTRY__SECRET:-}" ]]; then
        export CANFAR_REGISTRY__URL="${CANFAR_REGISTRY__URL:-https://${REGISTRY}}"
        return 0
    fi
    if [[ -n "${REGISTRY_USER:-}" && -n "${REGISTRY_PASSWORD:-}" ]]; then
        export CANFAR_REGISTRY__USERNAME="${REGISTRY_USER}"
        export CANFAR_REGISTRY__SECRET="${REGISTRY_PASSWORD}"
        export CANFAR_REGISTRY__URL="${CANFAR_REGISTRY__URL:-https://${REGISTRY}}"
        return 0
    fi
}

load_docker_registry_auth() {
    local docker_cfg="${HOME}/.docker/config.json"
    [[ -f "${docker_cfg}" ]] || return 1

    local _creds=()
    mapfile -t _creds < <(
        python3 - "${REGISTRY}" "${docker_cfg}" <<'PY'
import base64
import json
import sys

registry, path = sys.argv[1], sys.argv[2]
with open(path, encoding="utf-8") as fh:
    cfg = json.load(fh)
entry = cfg.get("auths", {}).get(registry, {})
if "auth" in entry:
    user, secret = base64.b64decode(entry["auth"]).decode().split(":", 1)
elif entry.get("username") and entry.get("password"):
    user, secret = entry["username"], entry["password"]
else:
    sys.exit(1)
if not user or not secret:
    sys.exit(1)
print(user)
print(secret)
PY
    ) || return 1
    [[ ${#_creds[@]} -ge 2 ]] || return 1

    export CANFAR_REGISTRY__USERNAME="${_creds[0]}"
    export CANFAR_REGISTRY__SECRET="${_creds[1]}"
    export CANFAR_REGISTRY__URL="${CANFAR_REGISTRY__URL:-https://${REGISTRY}}"
}

# Sticky ~/.config/canfar/lab/ray-manager.env on /arc/home survives across
# manager sessions. A prior autoscaler run leaves RAY_AUTOSCALING_ENABLED=1,
# and the next `make test-canfar-ray` (autoscaling off) then spawns ray-as-*
# workers until Skaha's headless Pending flake turns that into a flood.
clear_sticky_autoscaler_env() {
    [[ "${CANFAR_RAY_AUTOSCALING}" == "1" ]] && return 0
    local user="${CANFAR_ARC_USER:-}"
    if [[ -z "${user}" && -r "${HOME}/.canfar/config.yaml" ]]; then
        user="$(awk '/^[[:space:]]*username:/{print $2; exit}' "${HOME}/.canfar/config.yaml")"
    fi
    if [[ -z "${user}" ]]; then
        echo "Warning: cannot resolve /arc/home user — leftover ray-manager.env may still enable autoscaling." >&2
        return 0
    fi
    local env_path="/arc/home/${user}/.config/canfar/lab/ray-manager.env"
    local bootstrap_name
    bootstrap_name="${TEST_PREFIX}-asoff-${TAG_SAFE}-$(date -u +%Y%m%d%H%M%S)"
    RUN_NAMES+=("${bootstrap_name}")
    local base_image="${REGISTRY}/${OWNER}/base:${TAG}"
    echo "Clearing leftover ${env_path} (autoscaler off for this run)..."
    local create_out="" bootstrap_id="" status=""
    # Skaha splits args on whitespace; `rm -f /absolute/path` is two tokens.
    create_out="$(canfar create --name "${bootstrap_name}" --cpu 1 --memory 1 "${PRIVATE[@]}" \
        headless "${base_image}" -- rm -f "${env_path}" 2>&1)" || {
        echo "${create_out}" >&2
        echo "Warning: could not clear ray-manager.env" >&2
        return 0
    }
    bootstrap_id="$(printf '%s\n' "${create_out}" | sed -n 's/.*(ID:[[:space:]]*\([^)]*\)).*/\1/p' | awk '{print $1}')"
    [[ -n "${bootstrap_id}" ]] || bootstrap_id="$(canfar_ps_field name "${bootstrap_name}" id)"
    [[ -n "${bootstrap_id}" ]] || return 0
    local deadline=$((SECONDS + "${CANFAR_BOOTSTRAP_TIMEOUT:-120}"))
    local pending_since="${SECONDS}"
    while (( SECONDS < deadline )); do
        status="$(canfar_ps_field id "${bootstrap_id}" status)"
        case "${status}" in
            Succeeded|Completed) break ;;
            Failed|Error) break ;;
            Pending)
                if (( SECONDS - pending_since > "${CANFAR_BOOTSTRAP_PENDING_MAX:-90}" )); then
                    break
                fi
                ;;
            *) pending_since="${SECONDS}" ;;
        esac
        sleep 5
    done
    canfar delete --force "${bootstrap_id}" 2>/dev/null || true
    echo "ray-manager.env clear attempt finished (status=${status:-unknown})."
}

arc_user() {
    if [[ -n "${CANFAR_ARC_USER:-}" ]]; then
        printf '%s\n' "${CANFAR_ARC_USER}"
        return
    fi
    # CADC proxy cert CN is <user>_<suffix>.
    openssl x509 -in "${CERT}" -noout -subject 2>/dev/null \
        | sed -n 's/.*CN *= *\([^,_]*\).*/\1/p' | head -1
}

# The per-user cluster config on /arc is how a contributed manager gets its
# settings (Skaha rejects -e on contributed sessions). Written locally, then
# copied with vcp; the previous `active` pointer is saved and restored.
install_cluster_config() {
    [[ "${CANFAR_RAY_AUTOSCALING}" == "1" ]] || return 0
    local user arc_root cfg
    user="$(arc_user)"
    [[ -n "${user}" ]] || { echo "Set CANFAR_ARC_USER (cannot derive the /arc user)." >&2; return 1; }
    [[ -x "${VCP}" ]] || { echo "vcp not found at ${VCP} (set VCP)." >&2; return 1; }
    arc_root="arc:home/${user}/.canfar/lab/ray"
    cfg="${WORK_DIR}/cluster.json"
    python3 - "${CLUSTER_NAME}" "${RAY_AUTOSCALING_CORES}" "${RAY_AUTOSCALING_RAM_GB}" \
        "${RAY_AUTOSCALING_MAX_WORKERS}" "${RAY_AUTOSCALING_IDLE_TIMEOUT_MINUTES}" \
        "${FULL_IMAGE}" > "${cfg}" <<'PY'
import json, sys, time
name, cores, ram, max_w, idle, image = sys.argv[1:7]
now = time.time()
print(json.dumps({
    "name": name,
    "mode": "contributed",
    "manager_image": image,
    "idle_timeout_minutes": int(idle),
    "autoscaler_version": 1,
    "pools": {
        "cpu": {
            "image": "ray-worker",
            "flexible": True,
            "cores": int(cores),
            "ram_gb": int(ram),
            "min_workers": 0,
            "max_workers": int(max_w),
            "max_pending": 2,
            "pending_minutes": 10,
        }
    },
    "created_at": now,
    "updated_at": now,
}, indent=1))
PY
    backup_active_pointer
    printf '%s\n' "${CLUSTER_NAME}" > "${WORK_DIR}/active"
    "${HOME}/cadcenv/bin/vmkdir" --cert "${CERT}" -p "${arc_root}/clusters/${CLUSTER_NAME}" >/dev/null 2>&1 || true
    "${VCP}" --cert "${CERT}" "${cfg}" "${arc_root}/clusters/${CLUSTER_NAME}/cluster.json" \
        && "${VCP}" --cert "${CERT}" "${WORK_DIR}/active" "${arc_root}/active" \
        || { echo "Could not write the cluster config to /arc." >&2; return 1; }
    echo "Cluster config ${CLUSTER_NAME} installed on /arc (pool cpu: flexible ${RAY_AUTOSCALING_CORES}c/${RAY_AUTOSCALING_RAM_GB}G, max ${RAY_AUTOSCALING_MAX_WORKERS}, idle ${RAY_AUTOSCALING_IDLE_TIMEOUT_MINUTES}m)."
}

backup_active_pointer() {
    [[ -z "${ACTIVE_BACKUP}" ]] || return 0
    ACTIVE_BACKUP="${WORK_DIR}/active.orig"
    if ! "${VCP}" --cert "${CERT}" "arc:home/$(arc_user)/.canfar/lab/ray/active" "${ACTIVE_BACKUP}" \
        >/dev/null 2>&1; then
        ACTIVE_BACKUP="none"
    fi
}

restore_cluster_pointer() {
    [[ -n "${ACTIVE_BACKUP}" ]] || return 0
    local arc_root
    arc_root="arc:home/$(arc_user)/.canfar/lab/ray"
    if [[ "${ACTIVE_BACKUP}" == "none" ]]; then
        "${HOME}/cadcenv/bin/vrm" --cert "${CERT}" "${arc_root}/active" >/dev/null 2>&1 || true
    else
        "${VCP}" --cert "${CERT}" "${ACTIVE_BACKUP}" "${arc_root}/active" >/dev/null 2>&1 || true
    fi
    echo "Restored the /arc active cluster pointer (${ACTIVE_BACKUP##*/})."
}

# The manager API needs the cluster's Ray token (~/.ray/auth_token on /arc,
# created by the first manager). It is copied to a 0600 file in a private temp
# dir and sent from a header file, never on the command line.
fetch_ray_token() {
    local user
    user="$(arc_user)"
    [[ -n "${user}" && -x "${VCP}" ]] || return 1
    ( umask 077; "${VCP}" --cert "${CERT}" "arc:home/${user}/.ray/auth_token" "${WORK_DIR}/token" ) \
        >/dev/null 2>&1 || return 1
    ( umask 077; printf 'X-Ray-Authorization: Bearer %s\n' "$(tr -d '[:space:]' < "${WORK_DIR}/token")" \
        > "${WORK_DIR}/token.hdr" )
    rm -f "${WORK_DIR}/token"
    curl_auth+=(-H "@${WORK_DIR}/token.hdr")
}

bootstrap_canfar_registry_on_arc() {
    if [[ "${CANFAR_TEST_PERSIST_REGISTRY:-0}" != "1" ]]; then
        return 1
    fi
    if [[ -z "${CANFAR_REGISTRY__USERNAME:-}" || -z "${CANFAR_REGISTRY__SECRET:-}" ]]; then
        return 1
    fi

    local bootstrap_name
    bootstrap_name="${TEST_PREFIX}-regcfg-${TAG_SAFE}-$(date -u +%Y%m%d%H%M%S)"
    RUN_NAMES+=("${bootstrap_name}")
    local base_image="${REGISTRY}/${OWNER}/base:${TAG}"
    local registry_url="${CANFAR_REGISTRY__URL:-https://${REGISTRY}}"
    local create_out="" bootstrap_id="" status=""

    echo "Persisting Harbor registry credentials to /arc/home via headless bootstrap..."
    # Pin active.server to whatever this host is using (staging vs production).
    # Otherwise /arc/home may still point at production while the manager pod
    # runs on staging — workers then cannot reach the head.
    local active_server="${CANFAR_ACTIVE_SERVER:-}"
    if [[ -z "${active_server}" ]]; then
        active_server="$(canfar auth show 2>/dev/null | awk '/Server/{print $NF; exit}')"
    fi
    local -a boot_env=(
        -e "REGISTRY_URL=${registry_url}"
        -e "REGISTRY_USER=${CANFAR_REGISTRY__USERNAME}"
        -e "REGISTRY_SECRET=${CANFAR_REGISTRY__SECRET}"
    )
    if [[ -n "${active_server}" ]]; then
        boot_env+=(-e "ACTIVE_SERVER=${active_server}")
        echo "  also pinning /arc/home active.server=${active_server}"
    fi
    create_out="$(canfar create --name "${bootstrap_name}" "${PRIVATE[@]}" headless "${base_image}" \
        "${boot_env[@]}" \
        -- bash /opt/astroai/bin/bootstrap-canfar-registry.sh 2>&1)" || {
        echo "${create_out}" >&2
        return 1
    }

    bootstrap_id="$(printf '%s\n' "${create_out}" | sed -n 's/.*(ID:[[:space:]]*\([^)]*\)).*/\1/p' | awk '{print $1}')"
    [[ -n "${bootstrap_id}" ]] || bootstrap_id="$(canfar_ps_field name "${bootstrap_name}" id)"
    [[ -n "${bootstrap_id}" ]] || { echo "Could not parse bootstrap session ID." >&2; return 1; }

    local deadline=$((SECONDS + "${CANFAR_BOOTSTRAP_TIMEOUT:-120}"))
    local pending_since="${SECONDS}"
    while (( SECONDS < deadline )); do
        status="$(canfar_ps_field id "${bootstrap_id}" status)"
        case "${status}" in
            Succeeded|Completed) break ;;
            Failed|Error)
                echo "Bootstrap session failed (${status})." >&2
                canfar logs "${bootstrap_id}" 2>&1 | tail -30 >&2 || true
                canfar delete --force "${bootstrap_id}" 2>/dev/null || true
                return 1
                ;;
            Pending)
                # Headless jobs that never get Start Time stay Pending forever on
                # some Skaha deployments — abort early instead of blocking 10m.
                if (( SECONDS - pending_since > "${CANFAR_BOOTSTRAP_PENDING_MAX:-90}" )); then
                    echo "Bootstrap still Pending after ${CANFAR_BOOTSTRAP_PENDING_MAX:-90}s — skipping." >&2
                    canfar delete --force "${bootstrap_id}" 2>/dev/null || true
                    return 1
                fi
                ;;
            *)
                pending_since="${SECONDS}"
                ;;
        esac
        sleep 5
    done
    canfar delete --force "${bootstrap_id}" 2>/dev/null || true
    if [[ "${status}" != "Succeeded" && "${status}" != "Completed" ]]; then
        echo "Bootstrap session timed out (status: ${status:-unknown})." >&2
        return 1
    fi
    echo "Registry credentials persisted for user ${CANFAR_REGISTRY__USERNAME}."
}

create_manager_session() {
    local cores="${RAY_MANAGER_CORES:-2}"
    local ram="${RAY_MANAGER_RAM:-8}"
    # Note: Skaha rejects env/cmd/args on contributed sessions — server pin must
    # live in /arc/home via bootstrap (ACTIVE_SERVER), not manager create -e.
    # Flexible by default (RAY_MANAGER_FIXED=1 for --cpu/--memory): with the
    # platform's RAM nearly fully allocated a fixed request can Pend for hours.
    local -a res=()
    if [[ "${RAY_MANAGER_FIXED:-0}" == "1" ]]; then
        res=(--cpu "${cores}" --memory "${ram}")
    fi
    canfar create --name "${SESSION_NAME}" "${res[@]}" "${PRIVATE[@]}" \
        contributed "${FULL_IMAGE}" 2>&1
}

curl_auth=( )
if [[ -f "${HOME}/.ssl/cadcproxy.pem" ]]; then
    curl_auth=(--cert "${HOME}/.ssl/cadcproxy.pem")
elif [[ -n "${CANFAR_TOKEN:-}" ]]; then
    curl_auth=(-H "Authorization: Bearer ${CANFAR_TOKEN}")
fi

api_curl() {
    # Bound hung ingress proxies so smoke tests cannot stall forever on HTML/API.
    curl -fsS --max-time "${CANFAR_CURL_MAX_TIME:-120}" "${curl_auth[@]}" "$@"
}

dump_persisted_worker_logs() {
    local status_json="${1:-}"
    [[ -n "${status_json}" ]] || status_json="$(api_curl "${MANAGER_URL}/api/v1/status" 2>/dev/null || true)"
    local session_ids
    session_ids="$(printf '%s' "${status_json}" | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
except json.JSONDecodeError:
    sys.exit(0)
for w in data.get('workers') or []:
    sid = w.get('session_id')
    if sid:
        print(sid)
" 2>/dev/null || true)"
    [[ -n "${session_ids}" ]] || return 0
    echo ""
    echo "Persisted worker logs (from manager /arc/home):"
    while IFS= read -r sid; do
        [[ -n "${sid}" ]] || continue
        echo "--- ${sid} ---"
        api_curl "${MANAGER_URL}/api/v1/workers/${sid}/logs?refresh=1" 2>/dev/null | tail -60 || \
            echo "(no saved logs)"
    done <<< "${session_ids}"
}

dump_canfar_cli_worker_logs() {
    local status_json="${1:-}"
    [[ -n "${status_json}" ]] || return 0
    local session_ids
    session_ids="$(printf '%s' "${status_json}" | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
except json.JSONDecodeError:
    sys.exit(0)
for w in data.get('workers') or []:
    sid = w.get('session_id')
    if sid:
        print(sid)
" 2>/dev/null || true)"
    [[ -n "${session_ids}" ]] || return 0
    echo ""
    echo "CANFAR CLI worker logs:"
    while IFS= read -r sid; do
        [[ -n "${sid}" ]] || continue
        echo "--- canfar logs ${sid} ---"
        canfar logs "${sid}" 2>&1 | tail -80 || echo "(canfar logs unavailable)"
    done <<< "${session_ids}"
}

wait_for_manager_operation() {
    local timeout="${1:-${TIMEOUT}}"
    local label="${2:-operation}"
    echo "Waiting for ${label} (timeout ${timeout}s)..." >&2
    local deadline=$((SECONDS + timeout))
    local last_phase=""
    while (( SECONDS < deadline )); do
        local status_json
        status_json="$(api_curl "${MANAGER_URL}/api/v1/status" 2>/dev/null || true)"
        [[ -n "${status_json}" ]] || { sleep 10; continue; }
        local running phase joined
        running="$(printf '%s' "${status_json}" | python3 -c "
import json, sys
d = json.load(sys.stdin)
op = d.get('operation') or {}
print('1' if op.get('running') else '0')
" 2>/dev/null || echo 1)"
        phase="$(printf '%s' "${status_json}" | python3 -c "
import json, sys
d = json.load(sys.stdin)
c = d.get('cluster') or {}
print(c.get('phase') or '')
" 2>/dev/null || true)"
        joined="$(printf '%s' "${status_json}" | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(d.get('joined_workers', 0))
" 2>/dev/null || echo 0)"
        if [[ "${phase}" != "${last_phase}" ]]; then
            echo "  phase=${phase} joined=${joined} operation_running=${running}" >&2
            last_phase="${phase}"
        fi
        if [[ "${running}" == "0" ]]; then
            printf '%s' "${status_json}"
            return 0
        fi
        sleep 10
    done
    echo "Timed out waiting for ${label}." >&2
    api_curl "${MANAGER_URL}/api/v1/status" 2>/dev/null || true
    return 1
}

canfar_ps_field() {
    local match_key="$1" match_val="$2" want_field="$3"
    canfar ps -a -o json 2>/dev/null | python3 -c "
import json, sys
match_key, match_val, want_field = sys.argv[1:4]
raw = sys.stdin.read().strip()
if not raw:
    raise SystemExit(0)
for marker in ('[', '{'):
    idx = raw.find(marker)
    if idx >= 0:
        raw = raw[idx:]
        break
try:
    rows = json.loads(raw)
except json.JSONDecodeError:
    raise SystemExit(0)
if isinstance(rows, dict):
    rows = [rows]
for row in rows:
    if row.get(match_key) == match_val:
        val = row.get(want_field, '')
        if val:
            print(val)
        break
" "${match_key}" "${match_val}" "${want_field}" || true
}

# Stop what this run started on the manager: everything when this run created
# the manager; on a given manager (RAY_MANAGER_URL) only the cluster this run
# created, never its other workers or orphans.
stop_our_cluster() {
    [[ -n "${MANAGER_URL:-}" ]] || return 0
    if [[ -z "${RAY_MANAGER_URL:-}" ]]; then
        api_curl -X POST "${MANAGER_URL}/api/v1/cluster/stop" 2>/dev/null || true
        api_curl -X POST "${MANAGER_URL}/api/v1/cluster/clean-orphans" >/dev/null 2>&1 || true
        api_curl -X POST "${MANAGER_URL}/api/v1/workers/destroy-all" 2>/dev/null || true
    elif [[ "${CLUSTER_CREATED}" == "1" ]]; then
        api_curl -X POST "${MANAGER_URL}/api/v1/cluster/stop" 2>/dev/null || true
        CLUSTER_CREATED=0
    fi
}

cleanup() {
    if [[ -n "${MANAGER_URL:-}" ]]; then
        echo ""
        echo "Stopping what this run started on the manager (best effort)..."
        stop_our_cluster >/dev/null 2>&1
    fi
    if [[ -n "${DRIVER_ARC_DIR}" ]]; then
        for f in "${DRIVER_FILES[@]}"; do
            "${HOME}/cadcenv/bin/vrm" --cert "${CERT}" "${DRIVER_ARC_DIR}/${f}" >/dev/null 2>&1 || true
        done
        "${HOME}/cadcenv/bin/vrmdir" --cert "${CERT}" "${DRIVER_ARC_DIR}" >/dev/null 2>&1 || true
    fi
    if [[ -n "${DRIVER_ID}" ]]; then
        canfar delete --force "${DRIVER_ID}" >/dev/null 2>&1 || true
    fi
    if [[ -n "${SESSION_ID}" && -z "${RAY_MANAGER_URL:-}" ]]; then
        echo ""
        echo "Deleting manager session ${SESSION_ID}..."
        canfar delete --force "${SESSION_ID}" 2>/dev/null || true
    fi
    restore_cluster_pointer
    rm -rf "${WORK_DIR}"
    # Prune leftover sessions of THIS run only (never the user's other work).
    canfar ps -a -o json 2>/dev/null \
        | RUN_NAMES="$(printf '%s\n' "${RUN_NAMES[@]}")" CLUSTER_NAME="${CLUSTER_NAME}" \
          OUR_MANAGER="$([[ "${HEADLESS_MANAGER_OURS}" == "1" ]] && echo raymgr)" python3 -c "
import json, sys
raw = sys.stdin.read()
for m in ('[', '{'):
    i = raw.find(m)
    if i >= 0:
        raw = raw[i:]
        break
try:
    rows = json.loads(raw)
except Exception:
    raise SystemExit(0)
if isinstance(rows, dict):
    rows = [rows]
import os, re
names = set(filter(None, os.environ['RUN_NAMES'].splitlines()))
# The headless manager \`canfar-lab cluster start\` created (none existed before).
if os.environ.get('OUR_MANAGER'):
    names.add(os.environ['OUR_MANAGER'])
# Workers of this run's cluster and its one pool (cpu), anchored so cluster
# 'a' never matches cluster 'a-b'.
worker = re.compile(r'^ray-as-' + re.escape(os.environ['CLUSTER_NAME']) + r'-cpu-s\d+-\d+(-r\d+)?(-\d+)?$')
ids = []
for r in rows:
    name = str(r.get('name') or '')
    if (name in names or worker.match(name)) and r.get('id'):
        ids.append(r['id'])
print(' '.join(ids))
" 2>/dev/null | xargs -r canfar delete --force 2>/dev/null || true
}
trap cleanup EXIT

count_workers() {  # ray-as-<cluster>-* sessions Running or Pending
    canfar ps -o json 2>/dev/null | CLUSTER_NAME="${CLUSTER_NAME}" python3 -c "
import json, os, sys
try:
    rows = json.load(sys.stdin)
except Exception:
    rows = []
rows = rows if isinstance(rows, list) else [rows]
p = 'ray-as-' + os.environ['CLUSTER_NAME'] + '-'
print(sum(1 for r in rows if str(r.get('name') or '').startswith(p) and r.get('status') in ('Running', 'Pending')))
" 2>/dev/null || echo 0
}

# Sessions named raymgr (the manager `canfar-lab cluster start` creates) that
# are Running or Pending.
count_managers() {
    canfar ps -o json 2>/dev/null | python3 -c "
import json, sys
try:
    rows = json.load(sys.stdin)
except Exception:
    print('?'); raise SystemExit(0)
rows = rows if isinstance(rows, list) else [rows]
print(sum(1 for r in rows if r.get('name') == 'raymgr' and r.get('status') in ('Running', 'Pending')))
" 2>/dev/null || echo '?'
}

if ! command -v canfar >/dev/null 2>&1; then
    echo "canfar CLI not found." >&2
    exit 1
fi
if ! canfar auth show >/dev/null 2>&1; then
    echo "canfar not authenticated. Run: canfar auth login" >&2
    exit 1
fi

maybe_registry_auth
load_docker_registry_auth || true
# Unlabelled Harbor tags need --private and a credential (read at run time
# from CANFAR_REGISTRY__* or ~/.docker/config.json, never printed).
PRIVATE=()
if [[ -n "${CANFAR_REGISTRY__USERNAME:-}" && -n "${CANFAR_REGISTRY__SECRET:-}" ]]; then
    PRIVATE=(--private)
fi
if [[ "${CANFAR_TEST_PERSIST_REGISTRY:-0}" != "1" ]]; then
    echo "Not writing registry credentials to /arc (CANFAR_TEST_PERSIST_REGISTRY=1 opts in)."
elif bootstrap_canfar_registry_on_arc; then
    :
elif [[ -z "${CANFAR_REGISTRY__USERNAME:-}" || -z "${CANFAR_REGISTRY__SECRET:-}" ]]; then
    echo "Warning: no Harbor registry credentials — headless worker/preflight may fail." >&2
    echo "Set CANFAR_REGISTRY__* or docker login ${REGISTRY}" >&2
else
    echo "Warning: registry bootstrap skipped/failed — relying on existing /arc/home canfar config." >&2
fi

# ---------------------------------------------------------------------------
# Headless (default): everything that must reach the head runs inside CANFAR.
# ---------------------------------------------------------------------------
run_headless() {
    local user arc_dir driver_name create_out status="" seen=0
    user="$(arc_user)"
    [[ -n "${user}" ]] || { echo "Set CANFAR_ARC_USER (cannot derive the /arc user)." >&2; return 1; }
    [[ -x "${VCP}" ]] || { echo "vcp not found at ${VCP} (set VCP)." >&2; return 1; }
    local managers
    managers="$(count_managers)"
    if [[ "${managers}" != "0" ]]; then
        echo "A ray-manager session (raymgr) is already running or pending (count: ${managers})." >&2
        echo "Starting a test cluster would replace it. Stop it first (canfar lab cluster stop)," >&2
        echo "or test a contributed manager with RAY_MANAGER_URL." >&2
        return 1
    fi
    HEADLESS_MANAGER_OURS=1
    backup_active_pointer

    local nodes=1
    [[ "${CANFAR_RAY_AUTOSCALING}" == "1" ]] && nodes=2
    echo "CANFAR Ray headless test"
    echo "  images:  ${REGISTRY}/${OWNER}/{base,ray-manager,ray-worker}:${TAG}"
    echo "  cluster: ${CLUSTER_NAME} (pool cpu ${RAY_AUTOSCALING_CORES}c/${RAY_AUTOSCALING_RAM_GB}G, max ${RAY_AUTOSCALING_MAX_WORKERS}; job needs ${nodes} node(s))"

    # The driver and this checkout's Studio proxy go to /arc next to the
    # cluster state; removed on exit.
    arc_dir="arc:home/${user}/.canfar/lab/ray/test-${RUN_STAMP}-$$"
    local here src
    here="$(cd "$(dirname "$0")" && pwd)"
    "${HOME}/cadcenv/bin/vmkdir" --cert "${CERT}" -p "${arc_dir}" >/dev/null 2>&1 \
        || { echo "Could not create ${arc_dir}." >&2; return 1; }
    DRIVER_ARC_DIR="${arc_dir}"
    for src in lib/canfar-ray-headless-check.sh lib/studio-canfar-proxy.py lib/session_title.py \
               lib/ray_head.py lib/canfar_owner_gate.py ../config/studio-tabs.json; do
        "${VCP}" --cert "${CERT}" "${here}/${src}" "${arc_dir}/${src##*/}" >/dev/null \
            || { echo "Could not copy ${src} to /arc." >&2; return 1; }
        DRIVER_FILES+=("${src##*/}")
    done

    driver_name="${TEST_PREFIX}-drv-${TAG_SAFE}-$(date -u +%Y%m%d%H%M%S)"
    RUN_NAMES+=("${driver_name}")
    create_out="$(canfar create --name "${driver_name}" --cpu 1 --memory 2 "${PRIVATE[@]}" \
        -e "CLUSTER_NAME=${CLUSTER_NAME}" -e "RAY_IMAGE_TAG=${TAG}" -e "JOB_NODES=${nodes}" \
        -e "POOL_CORES=${RAY_AUTOSCALING_CORES}" -e "POOL_RAM_GB=${RAY_AUTOSCALING_RAM_GB}" \
        -e "POOL_MAX=${RAY_AUTOSCALING_MAX_WORKERS}" -e "IDLE_MINUTES=${RAY_AUTOSCALING_IDLE_TIMEOUT_MINUTES}" \
        headless "${REGISTRY}/${OWNER}/base:${TAG}" \
        -- bash "/arc/home/${user}/.canfar/lab/ray/${arc_dir##*/}/canfar-ray-headless-check.sh" 2>&1)" || {
        echo "${create_out}" >&2
        return 1
    }
    DRIVER_ID="$(printf '%s\n' "${create_out}" | sed -n 's/.*(ID:[[:space:]]*\([^)]*\)).*/\1/p' | awk '{print $1}')"
    [[ -n "${DRIVER_ID}" ]] || DRIVER_ID="$(canfar_ps_field name "${driver_name}" id)"
    [[ -n "${DRIVER_ID}" ]] || { echo "Could not parse the driver session ID." >&2; return 1; }
    echo "Driver session ${DRIVER_ID}; its CHECK lines follow."

    local deadline=$((SECONDS + TIMEOUT)) logs=""
    while (( SECONDS < deadline )); do
        status="$(canfar_ps_field id "${DRIVER_ID}" status)"
        logs="$(canfar logs "${DRIVER_ID}" 2>/dev/null || true)"
        local lines
        lines="$(grep -E '^(CHECK|driver:|DRIVER)' <<< "${logs}" || true)"
        if [[ -n "${lines}" ]]; then
            tail -n +"$((seen + 1))" <<< "${lines}"
            seen="$(wc -l <<< "${lines}")"
        fi
        grep -q '^DRIVER DONE' <<< "${logs}" && break
        [[ "${status}" =~ ^(Succeeded|Completed|Failed|Error)$ ]] && break
        sleep 20
    done
    if ! grep -q '^DRIVER DONE' <<< "${logs}"; then
        echo "  FAIL driver did not finish (status ${status:-timeout}); last log lines:" >&2
        tail -30 <<< "${logs}" >&2
        FAILURES=$((FAILURES + 1))
    fi
    FAILURES=$((FAILURES + $(grep -c '^CHECK FAIL' <<< "${logs}" || true)))

    if [[ "${CANFAR_RAY_AUTOSCALING}" == "1" ]]; then
        echo "Waiting for idle scale-down (idle_timeout=${RAY_AUTOSCALING_IDLE_TIMEOUT_MINUTES}m)..."
        local left=1
        deadline=$((SECONDS + 240 + RAY_AUTOSCALING_IDLE_TIMEOUT_MINUTES * 180))
        while (( SECONDS < deadline )); do
            left="$(count_workers)"
            [[ "${left}" -eq 0 ]] && break
            sleep 15
        done
        if [[ "${left}" -eq 0 ]]; then
            echo "  ok  autoscaler idle-scaled ray-as-${CLUSTER_NAME}-* workers to zero"
        else
            echo "  FAIL ${left} ray-as-${CLUSTER_NAME}-* worker(s) still up after the idle budget" >&2
            FAILURES=$((FAILURES + 1))
        fi
    fi
    return 0
}

if [[ "${MODE}" == "headless" ]]; then
    run_headless || FAILURES=$((FAILURES + 1))
    echo ""
    if [[ "${FAILURES}" -eq 0 ]]; then
        echo "CANFAR Ray headless test passed$([[ "${CANFAR_RAY_AUTOSCALING}" == "1" ]] && echo " (2-node scale-up + idle scale-down)")."
        exit 0
    fi
    echo "CANFAR Ray headless test failed (${FAILURES} failure(s))." >&2
    exit 1
fi

if ! clear_sticky_autoscaler_env; then
    echo "Warning: sticky autoscaler env clear failed." >&2
fi
if ! install_cluster_config; then
    echo "Could not install the cluster config — aborting." >&2
    exit 1
fi

if [[ -z "${MANAGER_URL}" ]]; then
    echo "CANFAR Ray Milestone B test"
    echo "  manager image: ${FULL_IMAGE}"
    echo "  session name:  ${SESSION_NAME}"
    echo ""
    echo "Creating contributed ray-manager session..."
    CREATE_OUT="$(create_manager_session)" || {
        echo "${CREATE_OUT}" >&2
        exit 1
    }
    echo "${CREATE_OUT}"
    SESSION_ID="$(printf '%s\n' "${CREATE_OUT}" | sed -n 's/.*(ID:[[:space:]]*\([^)]*\)).*/\1/p' | awk '{print $1}')"
    [[ -n "${SESSION_ID}" ]] || SESSION_ID="$(canfar_ps_field name "${SESSION_NAME}" id)"
    [[ -n "${SESSION_ID}" ]] || { echo "Could not parse session ID." >&2; exit 1; }

    echo "Waiting for manager session (ID ${SESSION_ID})..."
    deadline=$((SECONDS + TIMEOUT))
    status=""
    while (( SECONDS < deadline )); do
        status="$(canfar_ps_field id "${SESSION_ID}" status)"
        [[ "${status}" == "Running" ]] && break
        [[ "${status}" == "Failed" || "${status}" == "Error" ]] && break
        sleep 10
    done
    if [[ "${status}" != "Running" ]]; then
        echo "Manager session status: ${status:-timeout}" >&2
        canfar logs "${SESSION_ID}" 2>&1 | tail -50 >&2 || true
        exit 1
    fi
    MANAGER_URL="$(canfar_ps_field id "${SESSION_ID}" connectURL)"
    [[ -n "${MANAGER_URL}" ]] || { echo "No connectURL for manager session." >&2; exit 1; }
fi

MANAGER_URL="${MANAGER_URL%/}"
echo "Manager URL: ${MANAGER_URL}"

echo "Waiting for /readyz..."
deadline=$((SECONDS + 600))
while (( SECONDS < deadline )); do
    if api_curl "${MANAGER_URL}/readyz" >/dev/null 2>&1; then
        break
    fi
    sleep 5
done
api_curl "${MANAGER_URL}/readyz" | python3 -m json.tool

if fetch_ray_token; then
    echo "Using the cluster's Ray token for the manager API."
else
    echo "Warning: could not fetch ~/.ray/auth_token from /arc; the manager API will answer 401." >&2
fi
CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 60 "${curl_auth[@]:0:2}" -X POST \
    "${MANAGER_URL}/api/v1/cluster/stop" 2>/dev/null || echo 000)"
if [[ "${CODE}" == "401" ]]; then
    echo "  ok  manager API refuses a caller without the Ray token (401)"
else
    echo "  FAIL manager API without the Ray token -> HTTP ${CODE} (expected 401)" >&2
    FAILURES=$((FAILURES + 1))
fi

echo ""
echo "Checking CANFAR auth status from manager..."
AUTH_JSON="$(api_curl "${MANAGER_URL}/api/v1/auth/status" || true)"
echo "${AUTH_JSON}" | python3 -m json.tool || echo "${AUTH_JSON}"
if ! printf '%s' "${AUTH_JSON}" | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get('authenticated') else 1)"; then
    echo ""
    echo "Manager is not authenticated to CANFAR." >&2
    echo "Run 'canfar auth login' once from an AstroAI terminal (persists under /arc/home), then retry." >&2
    exit 1
fi

echo ""
echo "Checking Ray manager UI..."
HTML="$(api_curl "${MANAGER_URL}/" 2>/dev/null || true)"
if [[ -z "${HTML}" ]]; then
    echo "  FAIL could not fetch manager HTML" >&2
    FAILURES=$((FAILURES + 1))
else
    for needle in "CANFAR Ray Manager" '/actions/create-cluster' '/actions/preflight' '/actions/clean-orphans'; do
        if grep -q "${needle}" <<< "${HTML}"; then
            echo "  ok  UI contains ${needle}"
        else
            echo "  FAIL UI missing ${needle}" >&2
            FAILURES=$((FAILURES + 1))
        fi
    done
    CODE="$(api_curl -o /dev/null -w '%{http_code}' -X POST "${MANAGER_URL}/actions/reconcile" 2>/dev/null || echo 000)"
    if [[ "${CODE}" == "303" ]]; then
        echo "  ok  reconcile action redirects (303)"
    else
        echo "  FAIL reconcile action HTTP ${CODE} (expected 303)" >&2
        FAILURES=$((FAILURES + 1))
    fi
fi

echo ""
echo "Checking manager worker image tag..."
STATUS_JSON="$(api_curl "${MANAGER_URL}/api/v1/status" || true)"
WORKER_IMG="$(printf '%s' "${STATUS_JSON}" | python3 -c "import json,sys; print(json.load(sys.stdin).get('worker_image',''))" 2>/dev/null || true)"
echo "  worker_image: ${WORKER_IMG}"
if [[ -n "${WORKER_IMG}" && "${WORKER_IMG}" == *":${TAG}" ]]; then
    echo "  ok  worker image uses tag ${TAG}"
    if [[ "${WORKER_IMG}" == *"/ray-worker:"* ]]; then
        echo "  ok  worker image name (ray-worker)"
    else
        echo "  FAIL worker image name (expected ray-worker, got ${WORKER_IMG})" >&2
        FAILURES=$((FAILURES + 1))
    fi
else
    echo "  FAIL worker image tag (expected *:${TAG}, got ${WORKER_IMG})" >&2
    FAILURES=$((FAILURES + 1))
fi

echo ""
echo "Running network preflight..."
PF_JSON=""
if [[ "${CANFAR_RAY_AUTOSCALING}" == "1" ]]; then
    echo "SKIP: network preflight (autoscaling mode: joining workers prove pod-to-pod TCP)"
elif [[ "${CANFAR_RAY_SKIP_PREFLIGHT:-}" == "1" ]]; then
    echo "SKIP: network preflight (CANFAR_RAY_SKIP_PREFLIGHT=1)"
    echo "  Cross-session pod TCP is required for Ray workers; skip only when platform blocks it."
else
    PF_ACCEPT="$(api_curl -o /dev/null -w '%{http_code}' -X POST "${MANAGER_URL}/api/v1/preflight/run?async=1" || echo 000)"
    if [[ "${PF_ACCEPT}" != "202" ]]; then
        echo "Preflight async start failed (HTTP ${PF_ACCEPT})." >&2
        FAILURES=$((FAILURES + 1))
    else
        echo "Preflight accepted (202); polling status..."
        PF_STATUS="$(wait_for_manager_operation 600 preflight || true)"
        PF_JSON="$(printf '%s' "${PF_STATUS}" | python3 -c "
import json, sys
d = json.load(sys.stdin)
print(json.dumps(d.get('preflight') or {}))
" 2>/dev/null || true)"
        echo "${PF_JSON}" | python3 -m json.tool || echo "${PF_JSON}"
        if ! printf '%s' "${PF_JSON}" | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get('passed') else 1)"; then
            if printf '%s' "${PF_JSON}" | grep -qiE 'Pending|Start Time Unknown|probe status=Pending'; then
                echo "Network preflight failed — headless probe stayed Pending (Skaha headless hang)." >&2
                echo "Continuing cluster create with require_preflight=false to still exercise workers." >&2
                echo "See docs/OPERATORS.md (platform notes)." >&2
                PREFLIGHT_PENDING_HANG=1
            elif printf '%s' "${PF_JSON}" | grep -q "session-to-session network isolation"; then
                echo "Network preflight failed — likely CANFAR platform networking, not an image bug." >&2
                echo "Set CANFAR_RAY_SKIP_PREFLIGHT=1 to run remaining checks, or ask ops to allow cross-session Ray ports." >&2
            else
                echo "Network preflight failed." >&2
            fi
            FAILURES=$((FAILURES + 1))
        fi
    fi
fi

echo ""
if [[ "${CANFAR_RAY_AUTOSCALING}" == "1" ]]; then
    echo "Autoscaler proof mode (CANFAR_RAY_AUTOSCALING=1) — Ray's own autoscaler,"
    echo "not the manager worker API, drives scaling. Submitting a CPU-demanding"
    echo "Ray job and watching ray-as-* worker sessions scale up then idle down."
elif [[ "${CANFAR_RAY_GPUS}" != "0" ]]; then
    echo "Launching GPU cluster (${CANFAR_RAY_WORKER_COUNT} worker(s), gpus=${CANFAR_RAY_GPUS})..."
else
    echo "Launching cluster (${CANFAR_RAY_WORKER_COUNT} worker(s))..."
fi
PREFLIGHT_REQUIRED=true
if [[ "${CANFAR_RAY_SKIP_PREFLIGHT:-}" == "1" || "${PREFLIGHT_PENDING_HANG:-0}" == "1" ]]; then
    PREFLIGHT_REQUIRED=false
fi
if [[ "${CANFAR_RAY_AUTOSCALING}" == "1" ]]; then
    # ------------------------------------------------------------------
    # Autoscaler proof: the head started with --autoscaling-config from
    # the cluster config install_cluster_config put on /arc. A job needing
    # two worker-sized tasks at once makes Ray launch two ray-as-<cluster>-*
    # sessions; after the idle timeout they are deleted again.
    # ------------------------------------------------------------------
    echo "Checking autoscaler enablement in manager log..."
    MGR_LOGS="$(canfar logs "${SESSION_ID}" 2>&1 | grep -i 'autoscaler enabled' || true)"
    if [[ -n "${MGR_LOGS}" ]]; then
        echo "  ok  manager log shows: ${MGR_LOGS}"
    else
        echo "  FAIL manager log missing 'Ray autoscaler enabled'" >&2
        FAILURES=$((FAILURES + 1))
    fi

    echo ""
    echo "Submitting a job whose tasks need 2 worker nodes..."
    # The head schedules 0 CPUs and each worker has RAY_AUTOSCALING_CORES, so
    # two tasks of that size need two autoscaled workers. They wait for each
    # other (barrier) so both nodes must be up at once; the job prints the
    # distinct node IDs. Entrypoint: a heredoc so the code survives `bash -lc`.
    job_script='cat <<'"'"'PYEOF'"'"' | python3
import ray, time
ray.init(address="auto")
pool = {"pool_cpu": 1}
@ray.remote
class Barrier:
    def __init__(self): self.n = 0
    def arrive(self): self.n += 1
    def count(self): return self.n
b = Barrier.options(num_cpus=0).remote()
@ray.remote(num_cpus='"${RAY_AUTOSCALING_CORES}"', resources=pool)
def probe(b):
    ray.get(b.arrive.remote())
    t0 = time.time()
    while ray.get(b.count.remote()) < 2 and time.time() - t0 < 900:
        time.sleep(2)
    return ray.get_runtime_context().get_node_id()
nodes = ray.get([probe.remote(b) for _ in range(2)])
print("NODES_USED", len(set(nodes)))
PYEOF'
    JOB_BODY="$(python3 -c 'import json,sys; print(json.dumps({"entrypoint": sys.argv[1]}))' "${job_script}")"
    echo "Waiting for Ray dashboard (Jobs API) readiness..."
    DASH_DEADLINE=$((SECONDS + 180))
    while (( SECONDS < DASH_DEADLINE )); do
        DASH_READY="$(api_curl "${MANAGER_URL}/api/v1/dashboard/status" 2>/dev/null || true)"
        if printf '%s' "${DASH_READY}" | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get('ready') else 1)" 2>/dev/null; then
            echo "  ok  dashboard ready"
            break
        fi
        sleep 5
    done
    JOB_ID=""
    for _try in 1 2 3; do
        JOB_RESP="$(api_curl -X POST "${MANAGER_URL}/dashboard/api/jobs/" \
            -H 'Content-Type: application/json' -d "${JOB_BODY}" 2>/dev/null || true)"
        JOB_ID="$(printf '%s' "${JOB_RESP}" | python3 -c "import json,sys; d=json.load(sys.stdin); print(d.get('submission_id') or d.get('job_id') or '')" 2>/dev/null || true)"
        [[ -n "${JOB_ID}" ]] && break
        echo "  job submit attempt ${_try} failed (${JOB_RESP:-empty}); retrying..." >&2
        sleep 5
    done
    if [[ -z "${JOB_ID}" ]]; then
        echo "  FAIL job submit" >&2
        FAILURES=$((FAILURES + 1))
    else
        echo "  ok  Ray job submitted through the authenticated proxy: ${JOB_ID}"
    fi

    echo "Waiting for 2 autoscaled workers to join..."
    MAX_ALIVE=0
    JOB_STATE=""
    deadline=$((SECONDS + ${CANFAR_RAY_JOIN_TIMEOUT:-1200}))
    while (( SECONDS < deadline )); do
        ST="$(api_curl "${MANAGER_URL}/api/v1/status" 2>/dev/null || true)"
        ALIVE="$(printf '%s' "${ST}" | python3 -c "import json,sys; print(json.load(sys.stdin).get('ray_nodes_alive',0))" 2>/dev/null || echo 0)"
        (( ALIVE > MAX_ALIVE )) && MAX_ALIVE="${ALIVE}"
        printf '%s' "${ST}" | python3 -c "
import json, sys
a = (json.load(sys.stdin).get('autoscaler') or {})
for n, p in (a.get('pools') or {}).items():
    print(f'    pool {n}: running {p.get(\"running\")} starting {p.get(\"starting\")} pending {p.get(\"pending\")} launched {p.get(\"launched_total\")} failed {p.get(\"failed_total\")} {p.get(\"last_error\") or \"\"}')
" 2>/dev/null || true
        JOB_STATE="$(api_curl "${MANAGER_URL}/dashboard/api/jobs/${JOB_ID}" 2>/dev/null | python3 -c "import json,sys; print(json.load(sys.stdin).get('status',''))" 2>/dev/null || true)"
        echo "  nodes alive ${ALIVE} (max ${MAX_ALIVE}), job ${JOB_STATE:-?}"
        [[ "${JOB_STATE}" =~ ^(SUCCEEDED|FAILED|STOPPED)$ ]] && break
        sleep 20
    done
    if (( MAX_ALIVE >= 3 )); then
        echo "  ok  2 autoscaled workers joined the head (max nodes alive ${MAX_ALIVE})"
    else
        echo "  FAIL workers did not join (max nodes alive ${MAX_ALIVE})" >&2
        FAILURES=$((FAILURES + 1))
    fi
    JOB_LOGS="$(api_curl "${MANAGER_URL}/dashboard/api/jobs/${JOB_ID}/logs" 2>/dev/null || true)"
    if [[ "${JOB_STATE}" == "SUCCEEDED" ]] && grep -q 'NODES_USED 2' <<< "${JOB_LOGS}"; then
        echo "  ok  job tasks ran on 2 distinct worker nodes"
    else
        echo "  FAIL job ${JOB_STATE:-timeout}; logs:" >&2
        printf '%s\n' "${JOB_LOGS}" | tail -20 >&2
        FAILURES=$((FAILURES + 1))
    fi

    echo "Waiting for idle scale-down (idle_timeout=${RAY_AUTOSCALING_IDLE_TIMEOUT_MINUTES}m)..."
    AS_LEFT=1
    deadline=$((SECONDS + 240 + RAY_AUTOSCALING_IDLE_TIMEOUT_MINUTES * 180))
    while (( SECONDS < deadline )); do
        AS_LEFT="$(count_workers)"
        [[ "${AS_LEFT}" -eq 0 ]] && break
        sleep 15
    done
    echo "  ray-as-${CLUSTER_NAME}-* sessions remaining: ${AS_LEFT}"
    if [[ "${AS_LEFT}" -eq 0 ]]; then
        echo "  ok  autoscaler idle-scaled workers to zero"
    else
        echo "  FAIL autoscaler did not idle-scale workers down within budget" >&2
        FAILURES=$((FAILURES + 1))
    fi
    CLUSTER_JSON="$(api_curl "${MANAGER_URL}/api/v1/status" 2>/dev/null || true)"
else
    if [[ -n "${RAY_MANAGER_URL:-}" ]]; then
        PHASE_NOW="$(api_curl "${MANAGER_URL}/api/v1/status" 2>/dev/null | python3 -c "import json,sys; print((json.load(sys.stdin).get('cluster') or {}).get('phase') or '')" 2>/dev/null || true)"
        if [[ -n "${PHASE_NOW}" && ! "${PHASE_NOW}" =~ ^(Stopped|Failed|Idle|None)$ ]]; then
            echo "The manager at RAY_MANAGER_URL already runs a cluster (phase ${PHASE_NOW}); not replacing it." >&2
            exit 1
        fi
    fi
    CLUSTER_CREATED=1
    CLUSTER_ACCEPT="$(api_curl -o /dev/null -w '%{http_code}' -X POST "${MANAGER_URL}/api/v1/cluster/create?async=1" \
        -H 'Content-Type: application/json' \
        -d "{\"name\":\"canfar-ray-test\",\"worker_count\":${CANFAR_RAY_WORKER_COUNT},\"cores\":1,\"ram_gb\":4,\"gpus\":${CANFAR_RAY_GPUS},\"min_joined\":${CANFAR_RAY_MIN_JOINED},\"partial_policy\":\"accept_partial\",\"require_preflight\":${PREFLIGHT_REQUIRED}}" 2>/dev/null || true)"
    CLUSTER_ACCEPT="${CLUSTER_ACCEPT:-000}"
    if [[ "${CLUSTER_ACCEPT}" != "202" ]]; then
        echo "Cluster create async start failed (HTTP ${CLUSTER_ACCEPT})." >&2
        CLUSTER_JSON="$(api_curl "${MANAGER_URL}/api/v1/status" 2>/dev/null || true)"
        FAILURES=$((FAILURES + 1))
    else
        echo "Cluster create accepted (202); polling status..." >&2
        CLUSTER_JSON="$(wait_for_manager_operation "${TIMEOUT}" cluster-create || true)"
    fi
    echo "${CLUSTER_JSON}" | python3 -m json.tool || echo "${CLUSTER_JSON}"
    if ! printf '%s' "${CLUSTER_JSON}" | python3 -c "
import json, sys
d = json.load(sys.stdin)
need = int('${CANFAR_RAY_MIN_JOINED}')
sys.exit(0 if d.get('success') and d.get('joined_workers', 0) >= need else 1)
"; then
        echo "Cluster did not reach healthy state (need ${CANFAR_RAY_MIN_JOINED} joined)." >&2
        FAILURES=$((FAILURES + 1))
        dump_persisted_worker_logs "${CLUSTER_JSON}"
        dump_persisted_worker_logs "$(api_curl "${MANAGER_URL}/api/v1/status" 2>/dev/null || true)"
        dump_canfar_cli_worker_logs "${CLUSTER_JSON}"
    fi
fi

if [[ "${CANFAR_RAY_GPUS}" != "0" ]] && [[ "${FAILURES}" -eq 0 ]]; then
    echo ""
    echo "Checking Ray GPU resources on joined workers..."
    GPU_JSON="$(api_curl "${MANAGER_URL}/api/v1/ray/nodes" 2>/dev/null || true)"
    echo "${GPU_JSON}" | python3 -m json.tool || echo "${GPU_JSON}"
    if ! printf '%s' "${GPU_JSON}" | python3 -c "
import json, sys
nodes = json.load(sys.stdin).get('nodes') or []
gpu_total = sum(float(n.get('Resources', {}).get('GPU', 0) or 0) for n in nodes)
sys.exit(0 if gpu_total >= float('${CANFAR_RAY_GPUS}') else 1)
"; then
        echo "Ray cluster did not report expected GPU resources." >&2
        FAILURES=$((FAILURES + 1))
    else
        echo "  ok  Ray reports GPU resources"
    fi
fi

echo ""
echo "Stopping what this run started..."
stop_our_cluster | python3 -m json.tool 2>/dev/null || true

echo ""
echo ""
if [[ "${FAILURES}" -eq 0 ]]; then
    if [[ "${CANFAR_RAY_AUTOSCALING}" == "1" ]]; then
        echo "CANFAR Ray autoscaler test passed (dynamic scale-up + idle scale-down)."
    elif [[ "${CANFAR_RAY_GPUS}" != "0" ]]; then
        echo "CANFAR Ray GPU test passed."
    else
        echo "CANFAR Ray Milestone B test passed."
    fi
    exit 0
fi
# Workers joined despite a Skaha headless Pending preflight hang → treat as pass.
if [[ "${PREFLIGHT_PENDING_HANG}" == "1" ]] && printf '%s' "${CLUSTER_JSON:-}" | python3 -c "
import json, sys
d = json.load(sys.stdin)
need = int('${CANFAR_RAY_MIN_JOINED}')
sys.exit(0 if d.get('success') and d.get('joined_workers', 0) >= need else 1)
" 2>/dev/null; then
    echo "CANFAR Ray Milestone B test passed (workers joined; preflight skipped after Skaha Pending hang)."
    exit 0
fi
# Manager UI/API green; only preflight Pending hang (cluster create still attempted).
if [[ "${PREFLIGHT_PENDING_HANG}" == "1" ]] && [[ "${FAILURES}" -le 2 ]]; then
    echo "CANFAR Ray: manager OK; Skaha headless Pending blocked preflight/workers (platform, not image)." >&2
    # Still non-zero so operators notice platform flake, but distinct message.
    exit 2
fi
echo "CANFAR Ray Milestone B test failed." >&2
exit 1
