#!/bin/bash -e
# Science images as Ray workers (Docker, no CANFAR): a headless ray-manager
# head, one improc and one specproc worker started the way a pool launches
# them (image=improc|specproc, cmd=/opt/astroai/bin/start-ray-worker.sh, the
# env contract in docs/RAY.md), then a task pinned to each worker that imports
# that image's stack from its science venv.
#
# Usage: test-ray-science-local.sh   (TAG, then BUILD_TAG, else local, for all
#        the images; RAY_SCIENCE_IMAGES="improc specproc" picks the workers;
#        RAY_TEST_PREFIX prefixes container and network names)
# Needs ray-manager, improc and specproc at that tag (make build-ray,
# make build/improc, make build/specproc).

set -o pipefail

REGISTRY="${REGISTRY:-images.canfar.net}"
OWNER="${OWNER:-astroai}"
TAG="${TAG:-${BUILD_TAG:-local}}"
NETWORK="${RAY_TEST_PREFIX:-}canfar-ray-sci-$$"
FAKE_ARC="$(mktemp -d)"
FAKE_SCRATCH="$(mktemp -d)"
CLUSTER="sci$$"                           # cluster name: letters and digits
NAME="${RAY_TEST_PREFIX:-}ray-sci-$$"
MGR_NAME="${NAME}-mgr"
FAILURES=0
MGR="${REGISTRY}/${OWNER}/ray-manager:${TAG}"
read -r -a SCIENCE <<< "${RAY_SCIENCE_IMAGES:-improc specproc}"
CONTAINERS=("${MGR_NAME}")

pass() { echo "  ok  $*"; }
fail() { echo "  FAIL $*" >&2; FAILURES=$((FAILURES + 1)); }

cleanup() {
    docker rm -f "${CONTAINERS[@]}" >/dev/null 2>&1 || true
    docker network rm "${NETWORK}" >/dev/null 2>&1 || true
    rm -rf "${FAKE_ARC}" "${FAKE_SCRATCH}" 2>/dev/null || true
}
trap cleanup EXIT

HOME_IN="/arc/home/testuser"
HEARTBEAT="${HOME_IN}/.canfar/lab/ray/clusters/${CLUSTER}/manager-heartbeat"
# /scratch is per pod on CANFAR (Ray keeps its sockets there): one per container.
mkdir -p "${FAKE_ARC}/home/testuser" "${FAKE_SCRATCH}"/{mgr,improc,specproc}/ray/"${CLUSTER}"
chmod -R a+rwX "${FAKE_ARC}" "${FAKE_SCRATCH}"

echo "Science images as Ray workers (${TAG})"
echo "======================================"

# Cluster ABI: the head and every science image share the Ray pin and Python.
abi() { docker run --rm --entrypoint "$2" "$1" -c \
    'import sys, ray; print("%d.%d" % sys.version_info[:2], ray.__version__)'; }
HEAD_ABI="$(abi "${MGR}" /opt/canfar/bin/python)"
RAY_VERSION_EXPECTED="${HEAD_ABI#* }"
for sci in "${SCIENCE[@]}"; do
    img="${REGISTRY}/${OWNER}/${sci}:${TAG}"
    venv="/opt/astroai/venv/${sci}"
    got="$(abi "${img}" "${venv}/bin/python" 2>&1 || true)"
    if [[ "${got}" == "${HEAD_ABI}" ]]; then
        pass "${sci}: Python + Ray ${got} match the head"
    else
        fail "${sci}: Python + Ray '${got}' != head '${HEAD_ABI}'"
    fi
    # The worker contract at the ray-worker paths, Ray from the science venv,
    # and no worker entrypoint (batch jobs and Studio start as before).
    if docker run --rm --entrypoint bash "${img}" -c '
        test "${ASTROAI_RAY_VENV}" = "$1" \
        && test -x /opt/astroai/bin/start-ray-worker.sh \
        && test -x /opt/astroai/bin/ray-network-probe.sh \
        && test -r /opt/astroai/lib/ray-version.sh \
        && test -n "${RAY_IMAGE_TAG}" \
        && [[ "$(command -v ray)" == "$1/bin/ray" ]] \
        && [[ "$("$1/bin/ray" --version)" == *"$2"* ]] \
        && [[ "$(bash /opt/astroai/lib/ray-version.sh)" == "$2" ]]' _ "${venv}" "${RAY_VERSION_EXPECTED}"; then
        pass "${sci}: ASTROAI_RAY_VENV=${venv}, worker scripts, ray CLI"
    else
        fail "${sci}: worker contract (ASTROAI_RAY_VENV, scripts, ray CLI)"
    fi
    ep="$(docker image inspect -f '{{json .Config.Entrypoint}}' "${img}")"
    if [[ "${ep}" == "null" || "${ep}" == "[]" ]]; then
        pass "${sci}: no image entrypoint"
    else
        fail "${sci}: image entrypoint is ${ep}"
    fi
done

docker network create "${NETWORK}" >/dev/null
echo "Starting the head (ray-manager, headless)..."
docker run -d --name "${MGR_NAME}" --network "${NETWORK}" --shm-size=1g \
    -u "$(id -u):$(id -g)" -e HOME="${HOME_IN}" -e USER=testuser \
    -e RAY_CLUSTER_ID="${CLUSTER}" -e RAY_VERSION_EXPECTED="${RAY_VERSION_EXPECTED}" \
    -e RAY_MANAGER_MODE=headless -e skaha_sessionid=mgr1 \
    -v "${FAKE_ARC}:/arc" -v "${FAKE_SCRATCH}/mgr:/scratch" "${MGR}" >/dev/null

deadline=$((SECONDS + 150))
until docker run --rm --network "${NETWORK}" --entrypoint curl "${MGR}" \
        -fsS "http://${MGR_NAME}:5000/readyz" >/dev/null 2>&1; do
    if (( SECONDS > deadline )); then
        docker logs "${MGR_NAME}" 2>&1 | tail -40 >&2
        fail "head not ready"
        exit 1
    fi
    sleep 2
done
HEAD_IP="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "${MGR_NAME}")"
pass "head ready on ${HEAD_IP}"

# Each worker as the provider launches it: the image's own entrypoint, the
# worker script as the command, the pool resource and label.
for sci in "${SCIENCE[@]}"; do
    c="${NAME}-${sci}"
    CONTAINERS+=("${c}")
    docker run -d --name "${c}" --network "${NETWORK}" --shm-size=1g \
        -u "$(id -u):$(id -g)" -e HOME="${HOME_IN}" -e USER=testuser \
        -e RAY_CLUSTER_ID="${CLUSTER}" -e RAY_HEAD_IP="${HEAD_IP}" -e RAY_HEAD_PORT=6379 \
        -e RAY_VERSION_EXPECTED="${RAY_VERSION_EXPECTED}" \
        -e RAY_WORKER_CPUS=1 -e RAY_WORKER_GPUS=0 \
        -e RAY_SPILL_DIR="/scratch/ray/${CLUSTER}" \
        -e RAY_MANAGER_HEARTBEAT_PATH="${HEARTBEAT}" \
        -e RAY_MANAGER_HEARTBEAT_TIMEOUT_SECONDS=120 \
        -e RAY_AUTH_MODE=token -e RAY_AUTH_TOKEN_PATH="${HOME_IN}/.ray/auth_token" \
        -e RAY_WORKER_MEMORY_BYTES=2147483648 -e RAY_WORKER_OBJECT_STORE_BYTES=268435456 \
        -e RAY_WORKER_RESOURCES="pool_${sci}:1000" -e RAY_WORKER_LABELS="astroai.pool:${sci}" \
        -e RAY_NODE_TYPE_NAME="${sci}" -e skaha_sessionid="${sci}wrk1" \
        -v "${FAKE_ARC}:/arc" -v "${FAKE_SCRATCH}/${sci}:/scratch" \
        "${REGISTRY}/${OWNER}/${sci}:${TAG}" /opt/astroai/bin/start-ray-worker.sh >/dev/null
done

driver() {  # driver PY_ARGS... — a Ray driver on the head, with the token
    docker exec -i -e RAY_AUTH_MODE=token -e RAY_AUTH_TOKEN_PATH="${HOME_IN}/.ray/auth_token" \
        "${MGR_NAME}" /opt/canfar/bin/python - "$@"
}

echo "Waiting for the workers to join..."
deadline=$((SECONDS + 180))
joined=0
while (( SECONDS < deadline )); do
    joined="$(driver "${SCIENCE[@]}" <<'PY' 2>/dev/null || echo 0
import sys
import ray
ray.init(address="auto", logging_level="ERROR")
pools = {f"pool_{img}" for img in sys.argv[1:]}
print(sum(1 for n in ray.nodes() if n["Alive"] and pools & set(n["Resources"])))
PY
)"
    [[ "${joined}" == "${#SCIENCE[@]}" ]] && break
    sleep 5
done
if [[ "${joined}" == "${#SCIENCE[@]}" ]]; then
    pass "${SCIENCE[*]} worker(s) joined"
else
    fail "workers joined: ${joined:-0}/${#SCIENCE[@]}"
    for sci in "${SCIENCE[@]}"; do
        echo "--- ${sci} worker log" >&2
        docker logs "${NAME}-${sci}" 2>&1 | tail -25 >&2
    done
    exit 1
fi

echo "Running a task on each worker..."
if driver "${SCIENCE[@]}" <<'PY'
import json
import sys

import ray

STACKS = {
    "improc": ["torch", "torchfits", "xmatcher", "astropy", "photutils"],
    "specproc": ["torch", "torchfits", "xmatcher", "torchgaiaxp", "astropy"],
}


@ray.remote(num_cpus=1)
def probe(image, modules):
    import importlib
    import os
    import sys

    import torch

    out = {"image": image, "python": sys.executable, "venv": os.environ.get("ASTROAI_RAY_VENV"),
           "ray": ray.__version__, "sum": float(torch.arange(4.0).sum())}
    for m in modules:
        out[m] = getattr(importlib.import_module(m), "__version__", "ok")
    # Plain str: torch.__version__ is a torch type, and the driver has no torch.
    return {k: v if isinstance(v, float) else str(v) for k, v in out.items()}


ray.init(address="auto", logging_level="ERROR")
refs = [probe.options(resources={f"pool_{img}": 1}).remote(img, STACKS[img]) for img in sys.argv[1:]]
bad = 0
for r in ray.get(refs, timeout=600):
    print(json.dumps(r))
    venv = f"/opt/astroai/venv/{r['image']}"
    if r["venv"] != venv or not r["python"].startswith(venv + "/") or r["sum"] != 6.0:
        print(f"FAIL {r['image']}: task did not run in {venv}")
        bad += 1
    if r["ray"] != ray.__version__:
        print(f"FAIL {r['image']}: worker Ray {r['ray']} != driver {ray.__version__}")
        bad += 1
raise SystemExit(bad)
PY
then
    pass "a task ran in each science venv (${SCIENCE[*]}) and imported its stack"
else
    fail "remote tasks on the science workers"
    for sci in "${SCIENCE[@]}"; do
        docker logs "${NAME}-${sci}" 2>&1 | tail -15 >&2
    done
fi

echo ""
if [[ "${FAILURES}" -eq 0 ]]; then
    echo "Science Ray worker test passed."
    exit 0
fi
echo "${FAILURES} check(s) failed." >&2
exit 1
