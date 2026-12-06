#!/bin/bash
# Only the session proxy listens on the pod network: start a contributed image
# as Skaha does, open its tabs so tools that start on first use are running,
# then check every TCP listener in the container. Anything but :5000 must be
# bound to loopback: other sessions can reach a pod IP directly.
#
# Usage: ./scripts/test-listeners-local.sh <image> [tab paths...]
#   BUILD_TAG / TAG pick the tag (default local); LISTENERS_TEST_PREFIX
#   prefixes the container name.
set -euo pipefail

IMAGE="${1:?image}"
shift
TABS=("$@")
OWNER="${OWNER:-astroai}"
REGISTRY="${REGISTRY:-images.canfar.net}"
TAG="${TAG:-${BUILD_TAG:-local}}"
FULL_IMAGE="${REGISTRY}/${OWNER}/${IMAGE}:${TAG}"
NAME="${LISTENERS_TEST_PREFIX:-}listeners-${IMAGE}-$$"
HOME_DIR="$(mktemp -d)"
SCRATCH="$(mktemp -d)"
chmod 777 "${HOME_DIR}" "${SCRATCH}"
cleanup() {
    docker rm -f "${NAME}" >/dev/null 2>&1 || true
    rm -rf "${HOME_DIR}" "${SCRATCH}" 2>/dev/null || true
}
trap cleanup EXIT

docker run -d --name "${NAME}" -u "$(id -u):$(id -g)" \
    -e HOME=/arc/home/testuser -e USER=testuser -e skaha_sessionid=listeners01 \
    -e CANFAR_OWNER_GATE=off \
    -v "${HOME_DIR}:/arc/home/testuser" -v "${SCRATCH}:/scratch" \
    -p 127.0.0.1::5000 "${FULL_IMAGE}" /skaha/startup.sh >/dev/null
PORT="$(docker port "${NAME}" 5000/tcp | head -1 | sed 's/.*://')"
BASE="http://127.0.0.1:${PORT}/session/contrib/listeners01"

for _ in $(seq 1 90); do
    curl -fsS -o /dev/null -m 5 "http://127.0.0.1:${PORT}/" 2>/dev/null && break
    curl -sS -o /dev/null -m 5 -w '%{http_code}' "http://127.0.0.1:${PORT}/" 2>/dev/null | grep -qE '^(2|3|4)' && break
    docker inspect -f '{{.State.Running}}' "${NAME}" 2>/dev/null | grep -q true \
        || { docker logs "${NAME}" 2>&1 | tail -20 >&2; echo "FAIL: ${IMAGE} exited" >&2; exit 1; }
    sleep 2
done
# Tools that start the first time their tab is opened.
for tab in "${TABS[@]}"; do
    curl -sS -o /dev/null -m 10 "${BASE}${tab}" 2>/dev/null || true
done
sleep "${LISTENERS_SETTLE_S:-25}"
for tab in "${TABS[@]}"; do
    curl -sS -o /dev/null -m 10 "${BASE}${tab}" 2>/dev/null || true
done
sleep 5

# shellcheck disable=SC2016
LISTENERS="$(docker exec "${NAME}" python3 -c '
import socket, struct
for fam, path in ((4, "/proc/net/tcp"), (6, "/proc/net/tcp6")):
    try:
        rows = open(path).read().splitlines()[1:]
    except OSError:
        continue
    for row in rows:
        f = row.split()
        if f[3] != "0A":  # LISTEN
            continue
        hexip, hexport = f[1].split(":")
        raw = bytes.fromhex(hexip)
        if fam == 4:
            ip = socket.inet_ntop(socket.AF_INET, struct.pack("<I", int(hexip, 16)))
        else:
            ip = socket.inet_ntop(socket.AF_INET6, b"".join(raw[i:i + 4][::-1] for i in range(0, 16, 4)))
        print(f"{ip} {int(hexport, 16)}")
' | sort -u)"
echo "${IMAGE} listeners:"
sed 's/^/    /' <<<"${LISTENERS}"
bad=0
while read -r ip port; do
    [[ -z "${ip}" ]] && continue
    [[ "${port}" == 5000 ]] && continue
    case "${ip}" in
        127.*|::1|::ffff:127.*) ;;
        *) echo "FAIL: ${IMAGE}: ${ip}:${port} listens beyond loopback" >&2; bad=1 ;;
    esac
done <<<"${LISTENERS}"
grep -qE ' 5000$' <<<"${LISTENERS}" || { echo "FAIL: ${IMAGE}: nothing on :5000" >&2; bad=1; }
(( bad == 0 )) && echo "PASS: ${IMAGE}: only :5000 beyond loopback"
exit "${bad}"
