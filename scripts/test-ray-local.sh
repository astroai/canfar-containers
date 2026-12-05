#!/bin/bash -e
# Local Ray cluster: manager + worker join + smoke task.
#
# Usage:
#   test-ray-local.sh            full cluster formation + distributed smoke
#   test-ray-local.sh --smoke     fast smoke: manager startup + /readyz only

set -o pipefail

REGISTRY="${REGISTRY:-images.canfar.net}"
OWNER="${OWNER:-astroai}"
TAG="${BUILD_TAG:-local}"
NETWORK="${RAY_TEST_PREFIX:-}canfar-ray-test-$$"
FAKE_ARC="$(mktemp -d)"
FAKE_SCRATCH="$(mktemp -d)"
CLUSTER_ID="localtest"  # a valid cluster name ([a-z][a-z0-9]*), as the manager uses it
FAILURES=0
SMOKE=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --smoke) SMOKE=1; shift ;;
        *) echo "Unknown option: $1" >&2; exit 1 ;;
    esac
done

MGR="${REGISTRY}/${OWNER}/ray-manager:${TAG}"
WRK="${REGISTRY}/${OWNER}/ray-worker:${TAG}"
RAY_VERSION_EXPECTED="$(docker run --rm --entrypoint /opt/canfar/bin/python "${WRK}" \
    -c 'import ray; print(ray.__version__)')"

cleanup() {
    docker rm -f "${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}" "${RAY_TEST_PREFIX:-}ray-wrk-${CLUSTER_ID}" 2>/dev/null || true
    docker network rm "${NETWORK}" 2>/dev/null || true
    rm -rf "${FAKE_ARC}" "${FAKE_SCRATCH}"
}
trap cleanup EXIT

mkdir -p "${FAKE_ARC}/home/testuser" "${FAKE_SCRATCH}/ray/${CLUSTER_ID}"
chmod -R a+rwX "${FAKE_ARC}" "${FAKE_SCRATCH}"
HOME="/arc/home/testuser"
HEARTBEAT="${HOME}/.canfar/lab/ray/clusters/${CLUSTER_ID}/manager-heartbeat"

docker network create "${NETWORK}" >/dev/null

echo "Starting Ray manager..."
[[ "${SMOKE}" -eq 1 ]] && echo "(smoke mode — manager startup only, no cluster formation)"
docker run -d --name "${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}" \
    --network "${NETWORK}" --shm-size=1g \
    -u "$(id -u):$(id -g)" \
    -e HOME="${HOME}" \
    -e USER=testuser \
    -e RAY_CLUSTER_ID="${CLUSTER_ID}" \
    -e RAY_VERSION_EXPECTED="${RAY_VERSION_EXPECTED}" \
    -v "${FAKE_ARC}:/arc" \
    -v "${FAKE_SCRATCH}:/scratch" \
    "${MGR}" >/dev/null

echo "Waiting for manager /readyz..."
deadline=$((SECONDS + ${SMOKE_READYZ_TIMEOUT:-120}))
ready=0
while (( SECONDS < deadline )); do
    if docker run --rm --network "${NETWORK}" --entrypoint curl "${MGR}" \
        -fsS "http://${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}:5000/readyz" >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 2
done
if [[ "${ready}" -ne 1 ]]; then
    echo "Manager not ready:" >&2
    docker logs "${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}" 2>&1 | tail -40 >&2
    exit 1
fi
HEAD_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}")"
echo "Manager pod IP: ${HEAD_IP}"

# Token auth (P0): the token file is 0600 in a 0700 dir, and the manager API
# refuses callers without it.
TOKEN_FILE="${FAKE_ARC}/home/testuser/.ray/auth_token"
mode="$(stat -c %a "${TOKEN_FILE}" 2>/dev/null || echo missing)"
dmode="$(stat -c %a "$(dirname "${TOKEN_FILE}")" 2>/dev/null || echo missing)"
if [[ "${mode}" == "600" && "${dmode}" == "700" ]]; then
    echo "PASS token file 0600 (dir 0700)"
else
    echo "FAIL token file mode=${mode} dir=${dmode}" >&2
    FAILURES=$((FAILURES + 1))
fi
api() {  # api PATH [curl args...] — through the docker network, with the token
    local path="$1"; shift
    docker run --rm --network "${NETWORK}" -v "${FAKE_ARC}:/arc:ro" -u "$(id -u):$(id -g)" \
        --entrypoint bash "${MGR}" -c \
        'curl -fsS -H "Authorization: Bearer $(cat /arc/home/testuser/.ray/auth_token)" "$@"' \
        _ "$@" "http://${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}:5000${path}"
}
code="$(docker run --rm --network "${NETWORK}" --entrypoint curl "${MGR}" -s -o /dev/null \
    -w '%{http_code}' -X POST "http://${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}:5000/api/v1/cluster/stop")"
if [[ "${code}" == "401" ]]; then
    echo "PASS unauthenticated POST /api/v1/cluster/stop -> 401"
else
    echo "FAIL unauthenticated POST /api/v1/cluster/stop -> ${code}" >&2
    FAILURES=$((FAILURES + 1))
fi
if api /api/v1/status >/dev/null; then
    echo "PASS authenticated GET /api/v1/status"
else
    echo "FAIL authenticated GET /api/v1/status" >&2
    FAILURES=$((FAILURES + 1))
fi
code="$(docker run --rm --network "${NETWORK}" --entrypoint curl "${MGR}" -s -o /dev/null \
    -w '%{http_code}' "http://${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}:5000/dashboard/api/jobs/")"
if [[ "${code}" == "401" ]]; then
    echo "PASS unauthenticated dashboard proxy -> 401"
else
    echo "FAIL unauthenticated dashboard proxy -> ${code}" >&2
    FAILURES=$((FAILURES + 1))
fi
if api /dashboard/api/jobs/ >/dev/null; then
    echo "PASS authenticated dashboard proxy (token injected upstream)"
else
    echo "FAIL authenticated dashboard proxy" >&2
    FAILURES=$((FAILURES + 1))
fi

if [[ "${SMOKE}" -eq 1 ]]; then
    if [[ "${FAILURES}" -ne 0 ]]; then
        echo "Smoke failed." >&2
        exit 1
    fi
    echo "Smoke passed — manager /readyz OK, token auth enforced."
    exit 0
fi

echo "Starting Ray worker (background)..."
docker run -d --name "${RAY_TEST_PREFIX:-}ray-wrk-${CLUSTER_ID}" \
    --network "${NETWORK}" --shm-size=1g \
    -u "$(id -u):$(id -g)" \
    -e HOME="${HOME}" \
    -e USER=testuser \
    -e RAY_CLUSTER_ID="${CLUSTER_ID}" \
    -e RAY_HEAD_IP="${HEAD_IP}" \
    -e RAY_HEAD_PORT=6379 \
    -e RAY_VERSION_EXPECTED="${RAY_VERSION_EXPECTED}" \
    -e RAY_WORKER_CPUS=1 \
    -e RAY_WORKER_GPUS=0 \
    -e RAY_SPILL_DIR="/scratch/ray/${CLUSTER_ID}" \
    -e RAY_MANAGER_HEARTBEAT_PATH="${HEARTBEAT}" \
    -e RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS=120 \
    -e RAY_AUTH_MODE=token \
    -e RAY_AUTH_TOKEN_PATH="${HOME}/.ray/auth_token" \
    -e RAY_WORKER_MEMORY_BYTES=1073741824 \
    -e RAY_WORKER_OBJECT_STORE_BYTES=268435456 \
    -e RAY_WORKER_RESOURCES=pool_cpu:1000 \
    -e RAY_WORKER_LABELS=astroai.pool:cpu \
    -e RAY_NODE_TYPE_NAME=cpu \
    -e RAY_NODE_REGISTRY_DIR="${HOME}/.canfar/lab/ray/clusters/${CLUSTER_ID}/nodes" \
    -e skaha_sessionid=localwrk1 \
    -v "${FAKE_ARC}:/arc" \
    -v "${FAKE_SCRATCH}:/scratch" \
    "${WRK}" >/dev/null

echo "Waiting for worker to join Ray..."
deadline=$((SECONDS + 90))
NODES=0
while (( SECONDS < deadline )); do
    NODES="$(api /api/v1/status 2>/dev/null \
        | python3 -c "import json,sys; print(json.load(sys.stdin).get('ray_nodes_alive',0))" 2>/dev/null || echo 0)"
    if [[ "${NODES}" -ge 2 ]]; then
        echo "Ray nodes alive: ${NODES}"
        break
    fi
    sleep 3
done
if [[ "${NODES:-0}" -lt 2 ]]; then
    echo "Worker did not join Ray within timeout (nodes=${NODES:-0})." >&2
    docker logs "${RAY_TEST_PREFIX:-}ray-wrk-${CLUSTER_ID}" 2>&1 | tail -30 >&2
    FAILURES=$((FAILURES + 1))
fi

# The worker registered its IP for the provider and advertises its pool.
if [[ -s "${FAKE_ARC}/home/testuser/.canfar/lab/ray/clusters/${CLUSTER_ID}/nodes/localwrk1.json" ]]; then
    echo "PASS worker wrote nodes/localwrk1.json"
else
    echo "FAIL worker IP registry file missing" >&2
    FAILURES=$((FAILURES + 1))
fi
if api /api/v1/ray/nodes 2>/dev/null | python3 -c '
import json, sys
nodes = json.load(sys.stdin)
nodes = nodes.get("nodes", nodes) if isinstance(nodes, dict) else nodes
ok = any((n.get("Resources") or {}).get("pool_cpu") and (n.get("Resources") or {}).get("memory", 0) <= 1073741824 for n in nodes)
sys.exit(0 if ok else 1)'; then
    echo "PASS worker advertises pool_cpu and capped memory"
else
    echo "FAIL worker resources (pool_cpu / memory)" >&2
    FAILURES=$((FAILURES + 1))
fi

echo ""
echo "A driver in another pod without the token is refused..."
# Another pod on the network without the token (the threat: any session
# can reach the head's ports). It must not connect.
noauth_out="$(docker run --rm --network "${NETWORK}" -e HOME=/tmp -e RAY_AUTH_MODE=token \
    --entrypoint timeout "${WRK}" 60 /opt/canfar/bin/python -c \
    "import ray; ray.init(address='${HEAD_IP}:6379'); print('CONN' + 'ECTED', ray.cluster_resources())" 2>&1 || true)"
if grep -q CONNECTED <<< "${noauth_out}"; then
    echo "FAIL a driver without the token connected" >&2
    FAILURES=$((FAILURES + 1))
elif grep -qiE 'auth|token|unauthenticated' <<< "${noauth_out}"; then
    echo "PASS driver without the token refused ($(grep -oiE '[^.]*(auth|token)[^.]*' <<< "${noauth_out}" | head -1 | cut -c1-120))"
else
    echo "FAIL driver without the token failed for another reason:" >&2
    tail -5 <<< "${noauth_out}" >&2
    FAILURES=$((FAILURES + 1))
fi

echo ""
echo "Running distributed smoke test from manager..."
docker cp examples/ray/distributed_smoke_test.py "${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}:/tmp/smoke.py"
if docker exec -e RAY_AUTH_MODE=token -e RAY_AUTH_TOKEN_PATH="${HOME}/.ray/auth_token" \
    "${RAY_TEST_PREFIX:-}ray-mgr-${CLUSTER_ID}" python /tmp/smoke.py; then
    :
else
    FAILURES=$((FAILURES + 1))
fi

echo ""
if [[ "${FAILURES}" -eq 0 ]]; then
    echo "Local Ray cluster test passed."
    exit 0
fi
echo "Local Ray cluster test failed." >&2
exit 1
