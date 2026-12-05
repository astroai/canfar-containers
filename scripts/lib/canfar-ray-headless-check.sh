#!/bin/bash
# Inside a CANFAR headless session (base image), for scripts/test-canfar-ray.sh:
# start the user's headless Ray cluster the way a session does
# (`canfar-lab cluster start --mode headless`), then use it the way sessions
# do: the Jobs API on the head pod IP with the Ray token, Studio's /ray/ route
# (studio-canfar-proxy.py copied next to this script) and an autoscaled job.
#
# Prints "CHECK ok|FAIL <what>" lines and finally "DRIVER DONE fails=<n>".
# Never prints the token (it goes to curl from a 0600 header file).
#
# Env: CLUSTER_NAME, RAY_IMAGE_TAG (required); JOB_NODES (1), POOL_CORES (2),
# POOL_RAM_GB (4), POOL_MAX (2), IDLE_MINUTES (1), JOB_TIMEOUT_S (1500).
set -uo pipefail
: "${CLUSTER_NAME:?}" "${RAY_IMAGE_TAG:?}"
here="$(cd "$(dirname "$0")" && pwd)"
nodes="${JOB_NODES:-1}"
cores="${POOL_CORES:-2}"
fails=0
ok() { echo "CHECK ok   $*"; }
bad() { echo "CHECK FAIL $*"; fails=$((fails + 1)); }
done_() { echo "DRIVER DONE fails=${fails}"; exit 0; }
export PYTHONNOUSERSITE=1
unset PYTHONPATH
work="$(mktemp -d)"
chmod 700 "${work}"
trap 'kill "${proxy_pid:-}" 2>/dev/null; rm -rf "${work}"' EXIT

echo "driver: $(canfar-lab --version 2>/dev/null) ray image tag ${RAY_IMAGE_TAG}, cluster ${CLUSTER_NAME}"
canfar auth show >/dev/null 2>&1 || { bad "canfar is not authenticated in this session (canfar auth login once from a session)"; done_; }

# 1. Start: headless is the default; pass it anyway so a changed default shows.
if canfar-lab cluster start --name "${CLUSTER_NAME}" --mode headless \
    --pool "cpu:cores=${cores},ram=${POOL_RAM_GB:-4},max=${POOL_MAX:-2}" \
    --idle-timeout-minutes "${IDLE_MINUTES:-1}" --timeout 1500 --json \
    >"${work}/start.json" 2>"${work}/start.err"; then
    ok "canfar-lab cluster start --mode headless"
else
    bad "canfar-lab cluster start: $(tail -5 "${work}/start.err" | tr '\n' ' ')"
    done_
fi
jobs="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("jobs_address","") if d.get("mode")=="headless" else "")' "${work}/start.json")"
if [[ "${jobs}" =~ ^http://[0-9.]+:8265$ ]]; then
    ok "start reports a headless manager, jobs address on the head pod IP"
else
    bad "start result: $(head -c 400 "${work}/start.json")"
    done_
fi

# 2. head.json and the active pointer resolve to the same head (ray_head.py,
#    as Studio and the orx relay read them).
if python3 - "${jobs}" "${CLUSTER_NAME}" <<'PY'
import sys
sys.path.insert(0, "/opt/astroai/lib")
import ray_head
head, why = ray_head.resolve()
ok = head is not None and not why and head.dashboard_url == sys.argv[1] and head.cluster == sys.argv[2]
print(f"driver: head={head} why={why!r}")
sys.exit(0 if ok else 1)
PY
then ok "head.json + active pointer + fresh manager heartbeat"; else bad "head.json does not resolve to ${jobs}"; fi

# 3. The Jobs API on the pod IP needs the token.
( umask 077; printf 'Authorization: Bearer %s\n' "$(tr -d '[:space:]' < "${HOME}/.ray/auth_token")" > "${work}/hdr" )
code() { curl -s -o "${work}/body" -w '%{http_code}' --max-time 30 "$@"; }
c="$(code "${jobs}/api/version")"
[[ "${c}" == "401" || "${c}" == "403" ]] && ok "pod-IP Jobs API refuses a caller without the token (${c})" \
    || bad "pod-IP Jobs API without token -> ${c}"
c="$(code -H "@${work}/hdr" "${jobs}/api/version")"
[[ "${c}" == "200" ]] && ok "pod-IP Jobs API answers with the token" || bad "pod-IP Jobs API with token -> ${c}"

# 4. Studio's /ray/ route (this checkout's proxy) adds the token server-side.
if [[ -f "${here}/studio-canfar-proxy.py" ]]; then
    skaha_sessionid=raytest ASTROAI_STUDIO_PORT=5099 ASTROAI_TABS_FILE="${here}/studio-tabs.json" \
        ASTROAI_STUDIO_STATE="${work}/studio" python3 "${here}/studio-canfar-proxy.py" \
        >"${work}/proxy.log" 2>&1 &
    proxy_pid=$!
    S="http://127.0.0.1:5099/session/contrib/raytest/ray"
    for _ in $(seq 1 30); do curl -s -o /dev/null "${S}/" && break; sleep 1; done
    c="$(code "${S}/api/version")"
    [[ "${c}" == "200" ]] && grep -q ray_version "${work}/body" && ok "Studio /ray/ proxies the dashboard API" \
        || bad "Studio /ray/api/version -> ${c} ($(tail -3 "${work}/proxy.log" | tr '\n' ' '))"
    c="$(code -H 'Accept: text/html' "${S}/")"
    [[ "${c}" == "200" ]] && ok "Studio /ray/ serves the dashboard page" || bad "Studio /ray/ -> ${c}"
    c="$(code -X POST -H 'Content-Type: application/json' -d '{"entrypoint":"true"}' "${S}/api/jobs/")"
    [[ "${c}" == "403" ]] && ok "Studio /ray/ refuses a change without a token header" || bad "Studio /ray/ POST -> ${c}"
else
    bad "studio-canfar-proxy.py missing next to the driver"
fi

# 5. A job whose tasks need ${nodes} worker node(s): Ray's autoscaler adds
#    ray-as-${CLUSTER_NAME}-cpu-* sessions (the head schedules no tasks).
#    The tasks wait for each other, so all nodes must be up at once.
cat > "${work}/job.py" <<PY
import ray, time
ray.init(address="auto")
@ray.remote
class Barrier:
    def __init__(self): self.n = 0
    def arrive(self): self.n += 1
    def count(self): return self.n
b = Barrier.options(num_cpus=0).remote()
@ray.remote(num_cpus=${cores}, resources={"pool_cpu": 1})
def probe(b):
    ray.get(b.arrive.remote())
    t0 = time.time()
    while ray.get(b.count.remote()) < ${nodes} and time.time() - t0 < 1200:
        time.sleep(2)
    return ray.get_runtime_context().get_node_id()
print("NODES_USED", len(set(ray.get([probe.remote(b) for _ in range(${nodes})]))))
PY
body="$(python3 -c 'import json,sys; print(json.dumps({"entrypoint": "python3 -c " + __import__("shlex").quote(open(sys.argv[1]).read())}))' "${work}/job.py")"
c="$(code -X POST -H "@${work}/hdr" -H 'Content-Type: application/json' -d "${body}" "${jobs}/api/jobs/")"
job="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("submission_id") or d.get("job_id") or "")' "${work}/body" 2>/dev/null)"
if [[ "${c}" == "200" && -n "${job}" ]]; then
    ok "job submitted on the pod IP with the token: ${job}"
    state=""
    deadline=$((SECONDS + ${JOB_TIMEOUT_S:-1500}))
    while (( SECONDS < deadline )); do
        code -H "@${work}/hdr" "${jobs}/api/jobs/${job}" >/dev/null
        state="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("status",""))' "${work}/body" 2>/dev/null)"
        echo "driver: job ${state:-?} after $((SECONDS))s"
        [[ "${state}" =~ ^(SUCCEEDED|FAILED|STOPPED)$ ]] && break
        sleep 20
    done
    code -H "@${work}/hdr" "${jobs}/api/jobs/${job}/logs" >/dev/null
    if [[ "${state}" == "SUCCEEDED" ]] && grep -q "NODES_USED ${nodes}" "${work}/body"; then
        ok "job ran on ${nodes} autoscaled worker node(s)"
    else
        bad "job ${state:-timeout}: $(tail -c 600 "${work}/body" | tr '\n' ' ')"
    fi
else
    bad "job submit -> ${c}: $(head -c 300 "${work}/body")"
fi
done_
