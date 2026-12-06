#!/bin/bash -e
# Ray worker entrypoint — env contract in docs/RAY.md.

set -o pipefail

if [[ "${RAY_NETWORK_PROBE:-}" == "1" ]]; then
    exec /opt/astroai/bin/ray-network-probe.sh
fi

# ASTROAI_RAY_VENV: the venv that runs Ray (/opt/canfar in ray-worker; the
# science venv in improc and specproc). RAY_BIN / PYTHON_BIN override single
# binaries.
RAY_BIN="${RAY_BIN:-${ASTROAI_RAY_VENV:-/opt/canfar}/bin/ray}"
PYTHON_BIN="${PYTHON_BIN:-${ASTROAI_RAY_VENV:-/opt/canfar}/bin/python}"

die() { echo "ERROR: $*" >&2; exit 1; }

require_var() {
    local name="$1"
    [[ -n "${!name:-}" ]] || die "missing required env: ${name}"
}

require_var RAY_CLUSTER_ID
require_var RAY_HEAD_IP
require_var RAY_HEAD_PORT
require_var RAY_VERSION_EXPECTED
require_var RAY_WORKER_CPUS
require_var RAY_SPILL_DIR
require_var RAY_MANAGER_HEARTBEAT_PATH
require_var RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS

RAY_WORKER_GPUS="${RAY_WORKER_GPUS:-0}"

installed="$("${PYTHON_BIN}" -c 'import ray; print(ray.__version__)' 2>/dev/null || true)"
[[ "${installed}" == "${RAY_VERSION_EXPECTED}" ]] \
    || die "Ray version mismatch: installed=${installed} expected=${RAY_VERSION_EXPECTED}"

[[ -d /scratch && -w /scratch ]] || die "/scratch not writable"

# Headless sessions run as the user's CANFAR uid, which may have no passwd
# entry (`id -un` then fails). The worker sources no profile: nothing slow or
# interactive runs before Ray starts.
_session_user="${USER:-${LOGNAME:-$(id -un 2>/dev/null || true)}}"
# TMPDIR must exist (Ray, mktemp and pip use it); fall back to /tmp.
if [[ -n "${TMPDIR:-}" ]] && ! { mkdir -p "${TMPDIR}" 2>/dev/null && [[ -w "${TMPDIR}" ]]; }; then
    echo "WARN: TMPDIR=${TMPDIR} is not writable; using /tmp" >&2
    export TMPDIR=/tmp
fi

# CANFAR persistent storage: use /arc/home/$USER (or $HOME when already set there),
# not the /arc mount root. Team data lives under /arc/projects/<group>/ (POSIX ACL).
_canfar_home="/arc/home/${_session_user}"
if [[ -n "${_session_user}" && -d "${_canfar_home}" && -w "${_canfar_home}" ]]; then
    export HOME="${_canfar_home}"
elif [[ -n "${HOME:-}" && -d "${HOME}" && -w "${HOME}" ]]; then
    :
else
    echo "WARN: ${_canfar_home} not writable — shared /arc/home unavailable; heartbeat monitor disabled" >&2
    echo "  (CANFAR mounts user data at /arc/home/\$USER or /arc/projects/<group>/, not /arc root)" >&2
    export RAY_SKIP_HEARTBEAT=1
fi

if [[ "${RAY_SKIP_HEARTBEAT:-}" != "1" ]]; then
    case "${RAY_MANAGER_HEARTBEAT_PATH}" in
        /arc/home/*) ;;
        *)
            echo "WARN: heartbeat path must be under /arc/home/<user> (got ${RAY_MANAGER_HEARTBEAT_PATH}); disabling monitor" >&2
            export RAY_SKIP_HEARTBEAT=1
            ;;
    esac
fi

mkdir -p "${RAY_SPILL_DIR}"

worker_ip="$(hostname -i | awk '{print $1}')"
echo "Worker ${worker_ip} joining ${RAY_HEAD_IP}:${RAY_HEAD_PORT} (cluster ${RAY_CLUSTER_ID})"

if ! timeout 15 bash -c "echo >/dev/tcp/${RAY_HEAD_IP}/${RAY_HEAD_PORT}" 2>/dev/null; then
    die "cannot reach Ray head at ${RAY_HEAD_IP}:${RAY_HEAD_PORT}"
fi

ray_args=(
    --address="${RAY_HEAD_IP}:${RAY_HEAD_PORT}"
    --node-ip-address="${worker_ip}"
    --num-cpus="${RAY_WORKER_CPUS}"
    --block
)

# Memory (F7): advertise what the pool asked for, capped by the pod's cgroup
# limit, so a flexible pod does not claim the whole node's RAM.
cgroup_limit=""
for f in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
    if [[ -r "${f}" ]]; then
        v="$(cat "${f}")"
        if [[ "${v}" =~ ^[0-9]+$ ]] && (( v < 1<<60 )); then cgroup_limit="${v}"; fi
        break
    fi
done
mem_bytes="${RAY_WORKER_MEMORY_BYTES:-}"
store_bytes="${RAY_WORKER_OBJECT_STORE_BYTES:-}"
if [[ -n "${cgroup_limit}" ]]; then
    cap_heap=$(( cgroup_limit * 65 / 100 ))
    cap_store=$(( cgroup_limit * 20 / 100 ))
    if [[ -z "${mem_bytes}" ]] || (( mem_bytes > cap_heap )); then mem_bytes="${cap_heap}"; fi
    if [[ -z "${store_bytes}" ]] || (( store_bytes > cap_store )); then store_bytes="${cap_store}"; fi
fi
[[ -n "${mem_bytes}" ]] && ray_args+=(--memory="${mem_bytes}")
[[ -n "${store_bytes}" ]] && ray_args+=(--object-store-memory="${store_bytes}")
echo "Worker memory: heap=${mem_bytes:-auto} object_store=${store_bytes:-auto} cgroup=${cgroup_limit:-none}"

# Pool resources and labels arrive as "k:v,k:v" (Skaha args cannot carry JSON).
# --resources takes JSON; --labels takes "k=v,k=v" (Ray 2.60 deprecates JSON).
kv_to_json() {
    "${PYTHON_BIN}" - "$1" "$2" <<'PY'
import json, sys
raw, kind = sys.argv[1], sys.argv[2]
out = {}
for item in filter(None, raw.split(",")):
    k, _, v = item.partition(":")
    out[k] = float(v) if kind == "num" else v
print(json.dumps(out))
PY
}
if [[ -n "${RAY_WORKER_RESOURCES:-}" ]]; then
    ray_args+=(--resources="$(kv_to_json "${RAY_WORKER_RESOURCES}" num)")
fi
kv_to_labels() {
    local item out=()
    IFS=',' read -ra _items <<< "$1"
    for item in "${_items[@]}"; do
        [[ -n "${item}" ]] || continue
        [[ "${item}" == *:* ]] || die "bad label '${item}' in RAY_WORKER_LABELS (want key:value)"
        out+=("${item%%:*}=${item#*:}")
    done
    local IFS=','
    echo "${out[*]}"
}
if [[ -n "${RAY_WORKER_LABELS:-}" ]]; then
    ray_args+=(--labels="$(kv_to_labels "${RAY_WORKER_LABELS}")")
fi

# Autoscaler v2 matches Ray nodes to Skaha sessions by this id.
if [[ -n "${skaha_sessionid:-}" ]]; then
    export RAY_CLOUD_INSTANCE_ID="${skaha_sessionid}"
fi
[[ -n "${RAY_NODE_TYPE_NAME:-}" ]] && export RAY_NODE_TYPE_NAME
# How long a worker survives a head/GCS outage before exiting (Ray default 60 s).
if [[ -n "${RAY_GCS_RECONNECT_TIMEOUT_S:-}" ]]; then
    export RAY_gcs_rpc_server_reconnect_timeout_s="${RAY_GCS_RECONNECT_TIMEOUT_S}"
fi
# Token auth: RAY_AUTH_MODE=token and RAY_AUTH_TOKEN_PATH come from the
# provider (a path on /arc, never the token value).
if [[ "${RAY_AUTH_MODE:-}" == "token" ]]; then
    tok="${RAY_AUTH_TOKEN_PATH:-${HOME}/.ray/auth_token}"
    [[ -r "${tok}" ]] || die "RAY_AUTH_MODE=token but token file ${tok} is not readable"
    export RAY_AUTH_TOKEN_PATH="${tok}"
fi

# Tell the provider this pod's IP (Skaha does not report pod IPs).
if [[ -n "${RAY_NODE_REGISTRY_DIR:-}" && -n "${skaha_sessionid:-}" ]]; then
    if mkdir -p "${RAY_NODE_REGISTRY_DIR}" 2>/dev/null; then
        printf '{"session_id": "%s", "ip": "%s", "pool": "%s", "started": %s}\n' \
            "${skaha_sessionid}" "${worker_ip}" "${RAY_NODE_TYPE_NAME:-}" "$(date +%s)" \
            > "${RAY_NODE_REGISTRY_DIR}/${skaha_sessionid}.json.tmp" \
            && mv "${RAY_NODE_REGISTRY_DIR}/${skaha_sessionid}.json.tmp" \
                "${RAY_NODE_REGISTRY_DIR}/${skaha_sessionid}.json"
    fi
fi

if [[ "${RAY_WORKER_GPUS}" != "0" ]]; then
    if ! command -v nvidia-smi >/dev/null 2>&1; then
        die "RAY_WORKER_GPUS=${RAY_WORKER_GPUS} but nvidia-smi not found — launch workers with CANFAR gpu=${RAY_WORKER_GPUS}"
    fi
    gpu_visible="$(nvidia-smi -L 2>/dev/null | grep -c '^GPU ' || true)"
    if [[ "${gpu_visible}" -lt "${RAY_WORKER_GPUS}" ]]; then
        die "RAY_WORKER_GPUS=${RAY_WORKER_GPUS} but nvidia-smi reports ${gpu_visible} GPU(s)"
    fi
    ray_args+=(--num-gpus="${RAY_WORKER_GPUS}")
fi

export RAY_spill_dir="${RAY_SPILL_DIR}"

# ray start --block runs in the background so this shell can watch the
# manager heartbeat and forward SIGTERM (as PID 1 it would otherwise ignore it).
stop_ray() {
    "${RAY_BIN}" stop --force >/dev/null 2>&1 || true
    if [[ -n "${ray_pid:-}" ]]; then
        kill -TERM "${ray_pid}" 2>/dev/null || true
        wait "${ray_pid}" 2>/dev/null || true
    fi
}
trap 'echo "Worker stopping (signal)" >&2; stop_ray; exit 143' TERM INT

"${RAY_BIN}" start "${ray_args[@]}" &
ray_pid=$!

if [[ "${RAY_SKIP_HEARTBEAT:-}" == "1" ]]; then
    echo "Skipping manager heartbeat monitor (no shared /arc/home for this session)" >&2
fi
heartbeat_every="${RAY_MANAGER_HEARTBEAT_INTERVAL_S:-10}"
# A worker whose manager is gone (heartbeat file missing or older than the
# timeout) stops Ray and exits, so its session ends instead of idling.
while kill -0 "${ray_pid}" 2>/dev/null; do
    if [[ "${RAY_SKIP_HEARTBEAT:-}" != "1" ]]; then
        stale=""
        if [[ ! -f "${RAY_MANAGER_HEARTBEAT_PATH}" ]]; then
            stale="missing: ${RAY_MANAGER_HEARTBEAT_PATH}"
        else
            age=$(( $(date +%s) - $(stat -c %Y "${RAY_MANAGER_HEARTBEAT_PATH}" 2>/dev/null || echo 0) ))
            if (( age > RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS )); then
                stale="stale (${age}s > ${RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS}s)"
            fi
        fi
        if [[ -n "${stale}" ]]; then
            echo "Manager heartbeat ${stale}: stopping Ray and exiting" >&2
            stop_ray
            exit 3
        fi
    fi
    sleep "${heartbeat_every}" &
    wait $! 2>/dev/null || true
done
rc=0
wait "${ray_pid}" || rc=$?
echo "Ray exited (rc=${rc})" >&2
exit "${rc}"
