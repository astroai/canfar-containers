#!/bin/bash -e
# Local Ray failure and auth scenarios (Docker, no CANFAR):
#   1. workers without the token, or with a wrong one, never join;
#   2. workers join with pool resources/labels and memory capped by --memory;
#   3. one job's tasks run on 2 nodes;
#   4. a killed worker is replaced by a new one that joins;
#   5. the manager API answers 401 without/with a wrong token, reads work with
#      the token or the login cookie, changes (POST/DELETE) refuse the cookie
#      alone (403) and need the token in a header, every response forbids
#      framing, and the token is never echoed;
#   6. the head is headless (the default): head.json has its pod IP, the
#      dashboard answers there only with the token, Studio's /ray/ route
#      (studio-canfar-proxy.py) and the orx Jobs relay (orx-wire-compute.py)
#      reach it with the token added server-side, and test-canfar-ray.sh's
#      in-CANFAR driver passes against it;
#   7. a worker whose manager heartbeat goes stale stops Ray and exits; it
#      runs as a uid without a passwd entry and with an unusable TMPDIR, as
#      a CANFAR headless session can;
#   8. a head restart: the new head becomes ready, and the old workers
#      (unknown to the new GCS; no GCS fault tolerance without Redis) exit
#      instead of lingering as sessions that are not Ray nodes.
#
# Usage: test-ray-scenarios-local.sh   (BUILD_TAG=local by default;
#        RAY_TEST_PREFIX prefixes container and network names)

set -o pipefail

REGISTRY="${REGISTRY:-images.canfar.net}"
OWNER="${OWNER:-astroai}"
TAG="${BUILD_TAG:-local}"
NETWORK="${RAY_TEST_PREFIX:-}canfar-ray-scen-$$"
FAKE_ARC="$(mktemp -d)"
FAKE_SCRATCH="$(mktemp -d)"
CLUSTER_ID="${RAY_TEST_PREFIX:-}scen-$$"   # container names
CLUSTER="scen$$"                           # cluster name: letters and digits, as the manager uses it
MGR_NAME="${CLUSTER_ID}-mgr"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FAILURES=0
MGR="${REGISTRY}/${OWNER}/ray-manager:${TAG}"
WRK="${REGISTRY}/${OWNER}/ray-worker:${TAG}"
CONTAINERS=("${MGR_NAME}")

pass() { echo "  ok  $*"; }
fail() { echo "  FAIL $*" >&2; FAILURES=$((FAILURES + 1)); }

cleanup() {
    kill "${HEARTBEAT_PID:-}" "${STALE_PID:-}" 2>/dev/null || true
    docker rm -f "${CONTAINERS[@]}" >/dev/null 2>&1 || true
    docker network rm "${NETWORK}" >/dev/null 2>&1 || true
    rm -rf "${FAKE_ARC}" "${FAKE_SCRATCH}" 2>/dev/null || true
}
trap cleanup EXIT

RAY_VERSION_EXPECTED="$(docker run --rm --entrypoint /opt/canfar/bin/python "${WRK}" \
    -c 'import ray; print(ray.__version__)')"
HOME_IN="/arc/home/testuser"
STATE_DIR="${FAKE_ARC}/home/testuser/.canfar/lab/ray/clusters/${CLUSTER}"
mkdir -p "${STATE_DIR}" "${FAKE_SCRATCH}/ray/${CLUSTER}"
chmod -R a+rwX "${FAKE_ARC}" "${FAKE_SCRATCH}"
docker network create "${NETWORK}" >/dev/null

start_manager() {
    docker run -d --name "${MGR_NAME}" --network "${NETWORK}" --shm-size=1g \
        -u "$(id -u):$(id -g)" -e HOME="${HOME_IN}" -e USER=testuser \
        -e RAY_CLUSTER_ID="${CLUSTER}" -e RAY_VERSION_EXPECTED="${RAY_VERSION_EXPECTED}" \
        -e RAY_MANAGER_MODE=headless -e skaha_sessionid=mgr1 \
        -v "${FAKE_ARC}:/arc" -v "${FAKE_SCRATCH}:/scratch" "${MGR}" >/dev/null
}

# curl from a throwaway container on the test network (no token unless given).
ncurl() { docker run --rm --network "${NETWORK}" -v "${FAKE_ARC}:/arc:ro" -u "$(id -u):$(id -g)" \
    --entrypoint bash "${MGR}" -c "$1" _ "${@:2}"; }
BASE="http://${MGR_NAME}:5000"
TOKCMD='$(cat /arc/home/testuser/.ray/auth_token)'

wait_ready() {
    local deadline=$((SECONDS + ${1:-120}))
    while (( SECONDS < deadline )); do
        ncurl "curl -fsS ${BASE}/readyz" >/dev/null 2>&1 && return 0
        sleep 2
    done
    return 1
}

nodes_alive() {
    ncurl "curl -fsS -H \"Authorization: Bearer ${TOKCMD}\" ${BASE}/api/v1/status" 2>/dev/null \
        | python3 -c "import json,sys; print(json.load(sys.stdin).get('ray_nodes_alive',0))" 2>/dev/null \
        || echo 0
}

wait_nodes() {  # wait_nodes N TIMEOUT
    local deadline=$((SECONDS + $2)) n=0
    while (( SECONDS < deadline )); do
        n="$(nodes_alive)"
        (( n == $1 )) && return 0
        sleep 3
    done
    echo "    (nodes alive: ${n}, wanted $1)" >&2
    return 1
}

# start_worker NAME [docker args...] -- [extra -e args...]
start_worker() {
    local name="$1"; shift
    local -a dargs=() eargs=()
    while [[ $# -gt 0 && "$1" != "--" ]]; do dargs+=("$1"); shift; done
    [[ "${1:-}" == "--" ]] && shift
    eargs=("$@")
    CONTAINERS+=("${name}")
    # /scratch is per pod on CANFAR; a shared one would share Ray's temp dir.
    mkdir -p "${FAKE_SCRATCH}/pods/${name}" && chmod a+rwx "${FAKE_SCRATCH}/pods/${name}"
    docker run -d --name "${name}" --network "${NETWORK}" --shm-size=512m \
        -u "$(id -u):$(id -g)" "${dargs[@]}" \
        -e HOME="${HOME_IN}" -e USER=testuser \
        -e RAY_CLUSTER_ID="${CLUSTER}" -e RAY_HEAD_IP="${HEAD_IP}" -e RAY_HEAD_PORT=6379 \
        -e RAY_VERSION_EXPECTED="${RAY_VERSION_EXPECTED}" \
        -e RAY_WORKER_CPUS=1 -e RAY_WORKER_GPUS=0 \
        -e RAY_SPILL_DIR="/scratch/ray/${CLUSTER}" \
        -e RAY_MANAGER_HEARTBEAT_PATH="${HOME_IN}/.canfar/lab/ray/clusters/${CLUSTER}/manager-heartbeat" \
        -e RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS=300 \
        -e RAY_AUTH_MODE=token -e RAY_AUTH_TOKEN_PATH="${HOME_IN}/.ray/auth_token" \
        -e RAY_WORKER_RESOURCES=pool_cpu:1000 -e RAY_WORKER_LABELS=astroai.pool:cpu \
        -e RAY_NODE_TYPE_NAME=cpu -e RAY_GCS_RECONNECT_TIMEOUT_S=180 \
        "${eargs[@]}" -v "${FAKE_ARC}:/arc" -v "${FAKE_SCRATCH}/pods/${name}:/scratch" "${WRK}" >/dev/null
}

driver() {  # run Python on the head with the token
    docker exec -e RAY_AUTH_MODE=token -e RAY_AUTH_TOKEN_PATH="${HOME_IN}/.ray/auth_token" \
        "${MGR_NAME}" python -c "$1"
}

echo "Ray scenarios (local Docker)"
echo "============================"
start_manager
wait_ready 120 || { docker logs "${MGR_NAME}" 2>&1 | tail -40 >&2; exit 1; }
HEAD_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${MGR_NAME}")"
TOKEN_FILE="${FAKE_ARC}/home/testuser/.ray/auth_token"
(while true; do touch "${STATE_DIR}/manager-heartbeat" 2>/dev/null; sleep 5; done) &
HEARTBEAT_PID=$!

echo ""
echo "1. Workers without the right token"
python3 -c 'import secrets; print(secrets.token_hex(32))' > "${FAKE_ARC}/home/testuser/wrong_token"
start_worker "${CLUSTER_ID}-wrong" -- -e RAY_AUTH_TOKEN_PATH="${HOME_IN}/wrong_token"
start_worker "${CLUSTER_ID}-missing" -- -e RAY_AUTH_TOKEN_PATH="${HOME_IN}/no_such_token"
start_worker "${CLUSTER_ID}-nomode" -- -e RAY_AUTH_MODE= -e RAY_AUTH_TOKEN_PATH= -e HOME=/tmp
sleep 45
if [[ "$(nodes_alive)" == "1" ]]; then
    pass "no worker without the token joined (nodes alive: 1)"
else
    fail "a worker without the right token joined (nodes alive: $(nodes_alive))"
fi
# Capture logs first: `docker logs | grep -q` fails under pipefail (SIGPIPE).
wlog() { docker logs "$1" 2>&1 || true; }
if grep -q "token file .* is not readable" <<< "$(wlog "${CLUSTER_ID}-missing")"; then
    pass "missing token file: start-worker exits with a clear error"
else
    fail "missing token file: no clear error"
fi
# nomode (RAY_AUTH_MODE set but empty): Ray 2.60 starts and the head refuses
# it; Ray 2.61 refuses the empty mode itself ("Invalid RAY_AUTH_MODE ''").
# Either way the worker must not join (checked above) and must say why.
for w in wrong nomode; do
    if grep -qiE "InvalidAuthToken|AuthenticationError|Invalid RAY_AUTH_MODE" <<< "$(wlog "${CLUSTER_ID}-${w}")"; then
        pass "${w} token: Ray refuses with an auth error"
    else
        fail "${w} token: no auth error in the worker log"
        wlog "${CLUSTER_ID}-${w}" | tail -5 >&2
    fi
done
docker rm -f "${CLUSTER_ID}-wrong" "${CLUSTER_ID}-missing" "${CLUSTER_ID}-nomode" >/dev/null 2>&1 || true

echo ""
echo "2. Workers join with pool resources, labels and memory caps"
LIMIT=$((2 * 1024 * 1024 * 1024))
start_worker "${CLUSTER_ID}-w1" --memory "${LIMIT}" -- \
    -e RAY_WORKER_MEMORY_BYTES=$((8 * 1024 * 1024 * 1024)) -e skaha_sessionid=w1
start_worker "${CLUSTER_ID}-w2" -- -e RAY_WORKER_MEMORY_BYTES=1073741824 \
    -e RAY_WORKER_OBJECT_STORE_BYTES=268435456 -e skaha_sessionid=w2
if wait_nodes 3 120; then
    pass "2 workers joined"
else
    fail "2 workers did not join"
    for w in w1 w2; do echo "    --- ${w}" >&2; wlog "${CLUSTER_ID}-${w}" | tail -15 >&2; done
fi
NODES_JSON="$(driver 'import json, ray
ray.init(address="auto", logging_level="ERROR")
print(json.dumps([{"ip": n["NodeManagerAddress"], "r": n["Resources"], "l": n.get("Labels", {})}
                  for n in ray.nodes() if n["Alive"]]))' 2>/dev/null | tail -1)"
W1_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${CLUSTER_ID}-w1")"
W2_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${CLUSTER_ID}-w2")"
if python3 - "${NODES_JSON}" "${W1_IP}" "${W2_IP}" "${LIMIT}" <<'PY'
import json, sys
nodes, w1, w2, limit = json.loads(sys.argv[1]), sys.argv[2], sys.argv[3], int(sys.argv[4])
by_ip = {n["ip"]: n for n in nodes}
ok = True
for ip in (w1, w2):
    n = by_ip.get(ip)
    if not n or n["r"].get("pool_cpu") != 1000 or n["l"].get("astroai.pool") != "cpu":
        print(f"    worker {ip}: pool resource/label missing: {n}", file=sys.stderr)
        ok = False
r1, r2 = by_ip.get(w1, {}).get("r", {}), by_ip.get(w2, {}).get("r", {})
# w1: --memory 2 GiB caps the 8 GiB request to 65% heap and 20% object store.
if int(r1.get("memory", 0)) != limit * 65 // 100 or int(r1.get("object_store_memory", 0)) != limit * 20 // 100:
    print(f"    w1 memory not capped by its cgroup: {r1}", file=sys.stderr)
    ok = False
# w2: no cgroup limit, the requested values are used.
if int(r2.get("memory", 0)) != 1073741824 or int(r2.get("object_store_memory", 0)) != 268435456:
    print(f"    w2 memory not as requested: {r2}", file=sys.stderr)
    ok = False
sys.exit(0 if ok else 1)
PY
then
    pass "pool_cpu + astroai.pool on both; w1 capped to 65%/20% of 2 GiB; w2 as requested"
else
    fail "worker resources/labels/memory"
fi

echo ""
echo "3. One job's tasks run on 2 nodes"
OUT="$(driver 'import ray, time
ray.init(address="auto", logging_level="ERROR")
@ray.remote(num_cpus=1, resources={"pool_cpu": 1})
def where():
    time.sleep(3)
    return ray.get_runtime_context().get_node_id()
print("NODES_USED", len(set(ray.get([where.remote() for _ in range(4)]))))' 2>&1 | tail -1)"
if [[ "${OUT}" == "NODES_USED 2" ]]; then pass "4 tasks used 2 nodes"; else fail "tasks: ${OUT}"; fi

echo ""
echo "4. A killed worker is replaced"
docker rm -f "${CLUSTER_ID}-w2" >/dev/null
if wait_nodes 2 120; then pass "Ray marks the killed worker dead"; else fail "killed worker still alive"; fi
start_worker "${CLUSTER_ID}-w3" -- -e skaha_sessionid=w3
if wait_nodes 3 120; then pass "replacement worker joined"; else fail "replacement did not join"; fi
OUT="$(driver 'import ray
ray.init(address="auto", logging_level="ERROR")
@ray.remote(num_cpus=1)
def one(): return 1
print("SUM", sum(ray.get([one.remote() for _ in range(4)])))' 2>&1 | tail -1)"
if [[ "${OUT}" == "SUM 4" ]]; then pass "tasks run after the replacement"; else fail "tasks after replacement: ${OUT}"; fi

echo ""
echo "5. Manager API auth matrix"
ncurl '
tok="$(cat /arc/home/testuser/.ray/auth_token)"
fails=0
code() { curl -s -o /tmp/body -D /tmp/hdr -w "%{http_code}" "$@"; }
leak() { if grep -qF "${tok}" /tmp/body /tmp/hdr; then echo "  FAIL token echoed by $*"; fails=$((fails+1)); fi; }
B='"${BASE}"'
routes="GET:/ GET:/api/v1/status GET:/api/v1/auth/status GET:/api/v1/ray/nodes GET:/api/v1/dashboard/status
GET:/dashboard/ GET:/dashboard/api/version GET:/api/v1/workers/x/logs HEAD:/api/v1/status OPTIONS:/api/v1/status
GET:/api/v1/status/ GET://api/v1/status GET:/%61pi/v1/status POST:/api/v1/cluster/stop POST:/api/v1/cluster/create
POST:/api/v1/workers/launch POST:/api/v1/workers/destroy-all DELETE:/api/v1/workers/x POST:/actions/stop-cluster
POST:/actions/create-cluster POST:/api/v1/cluster/reconcile POST:/dashboard/api/jobs/"
for r in ${routes}; do
    m="${r%%:*}"; p="${r#*:}"
    for cred in none wrong; do
        case "${cred}" in
            none) c="$(code -X "${m}" "${B}${p}")" ;;
            wrong) c="$(code -X "${m}" -H "Authorization: Bearer x${tok}" -H "Cookie: astroai-ray-manager=1.x; ray-authentication-token=x" "${B}${p}")" ;;
        esac
        if [[ "${c}" != "401" && "${c}" != "303" ]]; then echo "  FAIL ${m} ${p} (${cred}) -> ${c}"; fails=$((fails+1)); fi
        leak "${m} ${p} (${cred})"
    done
done
# Right credentials: the token (Bearer and X-Ray-Authorization) and the login cookie.
curl -s -o /dev/null -c /tmp/jar --data-urlencode "token=${tok}" "${B}/login"
grep -q astroai-ray-manager /tmp/jar || { echo "  FAIL login set no cookie"; fails=$((fails+1)); }
for p in / /api/v1/status /api/v1/ray/nodes /dashboard/api/version /dashboard/; do
    for how in bearer xray cookie; do
        case "${how}" in
            bearer) c="$(code -H "Authorization: Bearer ${tok}" "${B}${p}")" ;;
            xray) c="$(code -H "Authorization: Bearer canfar-x" -H "X-Ray-Authorization: Bearer ${tok}" "${B}${p}")" ;;
            cookie) c="$(code -b /tmp/jar "${B}${p}")" ;;
        esac
        if [[ "${c}" != "200" ]]; then echo "  FAIL GET ${p} (${how}) -> ${c}"; fails=$((fails+1)); fi
        leak "GET ${p} (${how})"
    done
done
# Changes: the cookie alone is refused (another session on the same origin
# sends it too); the token in a header works.
for r in POST:/api/v1/cluster/reconcile POST:/api/v1/auth/check POST:/actions/reconcile \
         POST:/dashboard/api/jobs/ DELETE:/api/v1/workers/x; do
    m="${r%%:*}"; p="${r#*:}"
    c="$(code -X "${m}" -b /tmp/jar "${B}${p}")"
    [[ "${c}" == "403" ]] || { echo "  FAIL ${m} ${p} (cookie only) -> ${c}, want 403"; fails=$((fails+1)); }
done
c="$(code -X POST -b "ray-authentication-token=${tok}" "${B}/api/v1/auth/check")"
[[ "${c}" == "403" ]] || { echo "  FAIL POST with Ray cookie only -> ${c}, want 403"; fails=$((fails+1)); }
c="$(code -X POST -H "X-Ray-Authorization: Bearer ${tok}" "${B}/api/v1/cluster/reconcile")"
[[ "${c}" == "200" ]] || { echo "  FAIL POST reconcile (header) -> ${c}"; fails=$((fails+1)); }
c="$(code -X POST -b /tmp/jar -H "X-Ray-Authorization: Bearer ${tok}" "${B}/api/v1/auth/check")"
[[ "${c}" == "200" ]] || { echo "  FAIL POST auth/check (header) -> ${c}"; fails=$((fails+1)); }
# Never framed: manager pages, errors and the proxied dashboard.
for p in / /login /healthz /api/v1/status /dashboard/ /dashboard/api/version; do
    code -b /tmp/jar "${B}${p}" >/dev/null
    if ! grep -qi "^content-security-policy: frame-ancestors .none." /tmp/hdr \
        || ! grep -qi "^x-frame-options: DENY" /tmp/hdr; then
        echo "  FAIL ${p}: no frame-ancestors/X-Frame-Options"; fails=$((fails+1))
    fi
    if grep -qi "^set-cookie: ray-authentication-token" /tmp/hdr; then
        echo "  FAIL ${p}: Ray token cookie reached the browser"; fails=$((fails+1))
    fi
done
code -X POST -b /tmp/jar "${B}/api/v1/cluster/stop" >/dev/null
grep -qi "^x-frame-options: DENY" /tmp/hdr || { echo "  FAIL 403 lacks X-Frame-Options"; fails=$((fails+1)); }
c="$(code "${B}/healthz")"; [[ "${c}" == "200" ]] || { echo "  FAIL healthz -> ${c}"; fails=$((fails+1)); }
exit "${fails}"
' && pass "401 without/with wrong credentials; reads with token, X-Ray header or cookie; changes refuse the cookie alone (403) and work with the header; frame-ancestors/X-Frame-Options everywhere; token never echoed" \
  || fail "manager API auth matrix"

echo ""
echo "6. Headless head: head.json, dashboard on the pod IP, Studio /ray/, orx relay"
HEAD_JSON="${STATE_DIR}/head.json"
if python3 - "${HEAD_JSON}" "${HEAD_IP}" <<'PY'
import json, sys
rec = json.load(open(sys.argv[1]))
ok = (rec.get("mode") == "headless" and rec.get("ip") == sys.argv[2] and rec.get("dashboard_port") == 8265
      and rec.get("session_id") == "mgr1")
print(f"    head.json: {rec}")
sys.exit(0 if ok else 1)
PY
then pass "head.json: mode headless, pod IP, dashboard port, session id"; else fail "head.json"; fi
printf '%s\n' "${CLUSTER}" > "${FAKE_ARC}/home/testuser/.canfar/lab/ray/active"
STUDIO_NAME="${CLUSTER_ID}-studio"
CONTAINERS+=("${STUDIO_NAME}")
# Studio's proxy (stdlib) from this checkout, as another session of the user.
docker run -d --name "${STUDIO_NAME}" --network "${NETWORK}" -u "$(id -u):$(id -g)" \
    -e HOME="${HOME_IN}" -e USER=testuser -e skaha_sessionid=studio1 -e CANFAR_OWNER_GATE=off \
    -e ASTROAI_TABS_FILE=/src/config/studio-tabs.json -e ASTROAI_STUDIO_STATE=/tmp/studio \
    -v "${ROOT}:/src:ro" -v "${FAKE_ARC}:/arc" --entrypoint python3 "${MGR}" \
    /src/scripts/lib/studio-canfar-proxy.py >/dev/null
sleep 3
SB="http://${STUDIO_NAME}:5000/session/contrib/studio1"
ncurl '
tok="$(cat /arc/home/testuser/.ray/auth_token)"
fails=0
code() { curl -s -o /tmp/body -D /tmp/hdr -w "%{http_code}" "$@"; }
H='"${HEAD_IP}"'; S='"${SB}"'
# The head dashboard listens on the pod IP and needs the token there.
c="$(code "http://${H}:8265/api/version")"
[[ "${c}" == "401" || "${c}" == "403" ]] || { echo "  FAIL pod-IP dashboard without token -> ${c}"; fails=$((fails+1)); }
c="$(code -H "Authorization: Bearer ${tok}" "http://${H}:8265/api/version")"
[[ "${c}" == "200" ]] || { echo "  FAIL pod-IP dashboard with token -> ${c}"; fails=$((fails+1)); }
# Studio /ray/: no credentials from the browser; the proxy adds the token.
c="$(code "${S}/ray/api/version")"
[[ "${c}" == "200" ]] && grep -q ray_version /tmp/body || { echo "  FAIL /ray/api/version -> ${c}"; fails=$((fails+1)); }
c="$(code -H "Accept: text/html" "${S}/ray/")"
[[ "${c}" == "200" ]] && grep -qi "<html" /tmp/body || { echo "  FAIL /ray/ page -> ${c}"; fails=$((fails+1)); }
grep -qi "^x-frame-options: DENY" /tmp/hdr || { echo "  FAIL /ray/ lacks X-Frame-Options"; fails=$((fails+1)); }
c="$(code "${S}/ray/api/jobs/")"
[[ "${c}" == "200" ]] || { echo "  FAIL /ray/api/jobs/ -> ${c}"; fails=$((fails+1)); }
c="$(code -X POST -H "Content-Type: application/json" -d "{\"entrypoint\": \"echo hi\"}" "${S}/ray/api/jobs/")"
[[ "${c}" == "403" ]] || { echo "  FAIL /ray/ POST without token -> ${c}, want 403"; fails=$((fails+1)); }
c="$(code -X POST -H "X-Ray-Authorization: Bearer ${tok}" -H "Content-Type: application/json" \
    -d "{\"entrypoint\": \"echo studio-ray-ok\"}" "${S}/ray/api/jobs/")"
[[ "${c}" == "200" ]] || { echo "  FAIL /ray/ POST with token -> ${c}: $(head -c 200 /tmp/body)"; fails=$((fails+1)); }
if grep -qF "${tok}" /tmp/body /tmp/hdr; then echo "  FAIL token echoed"; fails=$((fails+1)); fi
exit "${fails}"
' && pass "dashboard on the pod IP needs the token; Studio /ray/ serves it (HTML, API) with the token added, refuses POST without a header token, never framed" \
  || { fail "Studio /ray/ against the headless head"; docker logs "${STUDIO_NAME}" 2>&1 | tail -10 >&2; }
# No cluster: a clear message instead of a proxy error.
mv "${FAKE_ARC}/home/testuser/.canfar/lab/ray/active" "${FAKE_ARC}/home/testuser/.canfar/lab/ray/active.off"
if ncurl "curl -s -H 'Accept: text/html' ${SB}/ray/" | grep -q "No Ray cluster"; then
    pass "Studio /ray/ without a cluster says how to start one"
else
    fail "Studio /ray/ without a cluster"
fi
mv "${FAKE_ARC}/home/testuser/.canfar/lab/ray/active.off" "${FAKE_ARC}/home/testuser/.canfar/lab/ray/active"
# orx sends no Ray token: the loopback relay adds it.
if docker run --rm --network "${NETWORK}" -u "$(id -u):$(id -g)" -e HOME="${HOME_IN}" -e USER=testuser \
    -e ASTROAI_RAY_RELAY_PORT=8266 -v "${ROOT}:/src:ro" -v "${FAKE_ARC}:/arc" \
    --entrypoint bash "${MGR}" -c '
        python3 /src/scripts/lib/orx-wire-compute.py --watch >/tmp/relay.log 2>&1 &
        for _ in $(seq 1 30); do curl -fsS -o /dev/null http://127.0.0.1:8266/api/version 2>/dev/null && break; sleep 0.5; done
        curl -fsS http://127.0.0.1:8266/api/jobs/ | grep -q studio-ray-ok \
            && grep -q "\"address\": \"http://127.0.0.1:8266\"" "${HOME}/.config/openresearch/ray.json"' ; then
    pass "orx relay: ray.json points at 127.0.0.1:8266 and the relay lists jobs on the head with the token"
else
    fail "orx relay against the headless head"
fi
# The in-CANFAR driver of test-canfar-ray.sh (headless mode), laid out as that
# test copies it to /arc, with `canfar-lab cluster start` stubbed to report
# this head: its checks must pass here before they run on CANFAR.
DRV="${FAKE_ARC}/home/testuser/drv"
mkdir -p "${DRV}/bin"
cp "${ROOT}/scripts/lib/canfar-ray-headless-check.sh" "${ROOT}/scripts/lib/studio-canfar-proxy.py" \
    "${ROOT}/scripts/lib/session_title.py" "${ROOT}/scripts/lib/ray_head.py" \
    "${ROOT}/scripts/lib/canfar_owner_gate.py" \
    "${ROOT}/config/studio-tabs.json" "${DRV}/"
printf '#!/bin/sh\nexit 0\n' > "${DRV}/bin/canfar"
cat > "${DRV}/bin/canfar-lab" <<STUB
#!/bin/sh
[ "\$1" = "--version" ] && { echo "canfar-lab (stub)"; exit 0; }
echo '{"cluster": "${CLUSTER}", "mode": "headless", "jobs_address": "http://${HEAD_IP}:8265"}'
STUB
chmod a+rx "${DRV}/bin/canfar" "${DRV}/bin/canfar-lab" && chmod -R a+rwX "${DRV}"
DRV_OUT="$(docker run --rm --network "${NETWORK}" -u "$(id -u):$(id -g)" -e HOME="${HOME_IN}" -e USER=testuser \
    -e CLUSTER_NAME="${CLUSTER}" -e RAY_IMAGE_TAG="${TAG}" -e JOB_NODES=1 -e POOL_CORES=1 \
    -e JOB_TIMEOUT_S=300 -v "${FAKE_ARC}:/arc" --entrypoint bash "${MGR}" \
    -c "PATH=${HOME_IN}/drv/bin:\${PATH} bash ${HOME_IN}/drv/canfar-ray-headless-check.sh" 2>&1)"
grep -E '^CHECK' <<< "${DRV_OUT}" | sed 's/^/    /'
if grep -q '^DRIVER DONE fails=0' <<< "${DRV_OUT}" && ! grep -q '^CHECK FAIL' <<< "${DRV_OUT}"; then
    pass "test-canfar-ray's in-CANFAR driver passes against this head"
else
    fail "in-CANFAR driver: $(tail -3 <<< "${DRV_OUT}")"
fi

echo ""
echo "7. Stale manager heartbeat: the worker stops Ray and exits"
STALE_BEAT="${FAKE_ARC}/home/testuser/.canfar/lab/ray/clusters/${CLUSTER}/stale-heartbeat"
# Fresh until the worker has joined, then never touched again.
(while true; do touch "${STALE_BEAT}" 2>/dev/null; sleep 3; done) &
STALE_PID=$!
before="$(nodes_alive)"
# USER unset and a uid without a passwd entry (as on CANFAR); TMPDIR unusable.
start_worker "${CLUSTER_ID}-stale" -- -e USER= -e skaha_sessionid=stale \
    -e TMPDIR=/nonexistent/tmp \
    -e RAY_MANAGER_HEARTBEAT_PATH="${HOME_IN}/.canfar/lab/ray/clusters/${CLUSTER}/stale-heartbeat" \
    -e RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS=25 -e RAY_MANAGER_HEARTBEAT_INTERVAL_S=3
if wait_nodes $((before + 1)) 90; then
    pass "worker joined as a uid without a passwd entry, TMPDIR fell back to /tmp"
else
    fail "stale-heartbeat worker never joined"; wlog "${CLUSTER_ID}-stale" | tail -10 >&2
fi
# wait returns 143 for the killed loop; under -e that would end the script.
kill "${STALE_PID}" 2>/dev/null || true
wait "${STALE_PID}" 2>/dev/null || true
# The heartbeat is no longer touched: after 25 s the worker must go.
deadline=$((SECONDS + 90)); t0=${SECONDS}
while (( SECONDS < deadline )); do
    [[ "$(docker inspect -f '{{.State.Running}}' "${CLUSTER_ID}-stale" 2>/dev/null)" == "true" ]] || break
    sleep 3
done
state="$(docker inspect -f '{{.State.Running}} {{.State.ExitCode}}' "${CLUSTER_ID}-stale" 2>/dev/null)"
if [[ "${state}" == "false 3" ]] && grep -q "Manager heartbeat stale" <<< "$(wlog "${CLUSTER_ID}-stale")"; then
    pass "worker exited (code 3) $((SECONDS - t0)) s after joining with a stale heartbeat"
else
    fail "stale heartbeat: worker state '${state}'"; wlog "${CLUSTER_ID}-stale" | tail -8 >&2
fi
if wait_nodes "${before}" 90; then pass "its Ray node is gone"; else fail "stale worker's node still alive"; fi
if grep -q "TMPDIR=/nonexistent/tmp is not writable" <<< "$(wlog "${CLUSTER_ID}-stale")"; then
    pass "unusable TMPDIR reported and replaced"
else
    fail "no TMPDIR fallback message"
fi

echo ""
echo "8. Head restart (new head ready; orphaned workers exit)"
docker restart -t 5 "${MGR_NAME}" >/dev/null
NEW_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${MGR_NAME}")"
if [[ "${NEW_IP}" != "${HEAD_IP}" ]]; then
    echo "    (head IP changed ${HEAD_IP} -> ${NEW_IP}; workers cannot reconnect)"
fi
if wait_ready 120; then pass "manager and head ready after restart"; else fail "head not ready after restart"; fi
sleep 20
running=0
for w in w1 w3; do
    [[ "$(docker inspect -f '{{.State.Running}}' "${CLUSTER_ID}-${w}" 2>/dev/null)" == "true" ]] && running=$((running + 1))
done
n="$(nodes_alive)"
echo "    worker containers running: ${running}/2; Ray nodes alive: ${n}"
if (( n >= 1 )); then pass "restarted head serves the API"; else fail "restarted head: nodes=${n}"; fi
# Orphaned workers must exit (a CANFAR session that is not a Ray node would
# hold its resources forever): by the reconnect timeout (180 s) plus slack.
deadline=$((SECONDS + 240)); t0=${SECONDS}
while (( SECONDS < deadline )); do
    running=0
    for w in w1 w3; do
        [[ "$(docker inspect -f '{{.State.Running}}' "${CLUSTER_ID}-${w}" 2>/dev/null)" == "true" ]] && running=$((running + 1))
    done
    (( running == 0 )) && break
    sleep 5
done
if (( running == 0 )); then
    pass "orphaned workers exited $((SECONDS - t0)) s after the head came back"
else
    fail "orphaned workers still running $((SECONDS - t0)) s after the head restart"
    wlog "${CLUSTER_ID}-w1" | tail -5 >&2
fi

echo ""
if [[ "${FAILURES}" -eq 0 ]]; then
    echo "Ray scenarios passed."
    exit 0
fi
echo "${FAILURES} Ray scenario check(s) failed." >&2
exit 1
