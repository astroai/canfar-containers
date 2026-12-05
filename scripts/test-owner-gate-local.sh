#!/bin/bash
# Owner gate on a contributed image's :5000 front (docs/SECURITY.md), against
# a stub CADC whoami: no cookie and another user's cookie get 401, the owner's
# cookie gets through (HTTP and WebSocket), loopback bypasses the gate, the
# health path answers without a cookie, and whoami down gives 503.
#
# Usage: ./scripts/test-owner-gate-local.sh <studio|terminal|openscience|openresearch>
#   BUILD_TAG / TAG pick the tag (default local); GATE_TEST_PREFIX prefixes
#   container and network names.
set -euo pipefail

IMAGE="${1:?image}"
OWNER="${OWNER:-astroai}"
REGISTRY="${REGISTRY:-images.canfar.net}"
TAG="${TAG:-${BUILD_TAG:-local}}"
FULL_IMAGE="${REGISTRY}/${OWNER}/${IMAGE}:${TAG}"
P="${GATE_TEST_PREFIX:-}gate-${IMAGE}-$$"
NET="${P}-net"
STUB="${P}-whoami"
NAME="${P}-session"
HOME_DIR="$(mktemp -d)"
SCRATCH="$(mktemp -d)"
chmod 777 "${HOME_DIR}" "${SCRATCH}"
fails=0
pass() { echo "  ok  $*"; }
fail() { echo "  FAIL $*" >&2; fails=$((fails + 1)); }
cleanup() {
    docker rm -f "${NAME}" "${STUB}" >/dev/null 2>&1 || true
    docker network rm "${NET}" >/dev/null 2>&1 || true
    rm -rf "${HOME_DIR}" "${SCRATCH}" 2>/dev/null || true
}
trap cleanup EXIT

case "${IMAGE}" in
    studio|improc-studio|specproc-studio) WS_PATH=/terminal/ws; WS_WARM=/terminal/; WS_101=1 ;;
    terminal) WS_PATH=/ws; WS_WARM=/; WS_101=1 ;;
    openresearch) WS_PATH=/astroai-terminal/ws; WS_WARM=/astroai-terminal/; WS_101=1 ;;
    *) WS_PATH=/ws; WS_WARM=/; WS_101=0 ;;  # openscience: the gate must let it through
esac

docker network create "${NET}" >/dev/null
# Stub whoami: owner-cookie is the owner, other-cookie someone else, else 401.
# shellcheck disable=SC2016
docker run -d --name "${STUB}" --network "${NET}" --network-alias whoami \
    --entrypoint python3 "${FULL_IMAGE}" -c '
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
USERS = {"owner-cookie": "testuser", "other-cookie": "someoneelse"}
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        v = (self.headers.get("Cookie") or "").partition("CADC_SSO=")[2]
        if v in USERS:
            self.send_response(302)
            self.send_header("Location", "https://stub/ac/users/%s?idType=http" % USERS[v])
        else:
            self.send_response(401)
        self.send_header("Content-Length", "0")
        self.end_headers()
    def log_message(self, *a): pass
ThreadingHTTPServer(("0.0.0.0", 8080), H).serve_forever()
' >/dev/null

docker run -d --name "${NAME}" --network "${NET}" -u "$(id -u):$(id -g)" \
    -e HOME=/arc/home/testuser -e USER=testuser -e skaha_username=testuser \
    -e skaha_sessionid=gate01 -e CANFAR_WHOAMI_URL=http://whoami:8080/ac/whoami \
    -v "${HOME_DIR}:/arc/home/testuser" -v "${SCRATCH}:/scratch" \
    -p 127.0.0.1::5000 "${FULL_IMAGE}" /skaha/startup.sh >/dev/null
PORT="$(docker port "${NAME}" 5000/tcp | head -1 | sed 's/.*://')"
BASE="http://127.0.0.1:${PORT}"

echo "Owner gate: ${FULL_IMAGE}"
for _ in $(seq 1 90); do
    [[ "$(curl -s -m 5 "${BASE}/_canfar/healthz" 2>/dev/null)" == ok ]] && break
    docker inspect -f '{{.State.Running}}' "${NAME}" 2>/dev/null | grep -q true \
        || { docker logs "${NAME}" 2>&1 | tail -20 >&2; echo "FAIL: ${IMAGE} exited" >&2; exit 1; }
    sleep 2
done

# Let the app finish starting (from loopback, past the gate) so the owner's
# requests below reach it rather than a "starting" reply.
for _ in $(seq 1 60); do
    c="$(docker exec "${NAME}" curl -s -o /dev/null -m 10 -w '%{http_code}' http://127.0.0.1:5000/ 2>/dev/null || true)"
    [[ "${c}" =~ ^(200|30[0-9])$ ]] && break
    sleep 3
done

code() { curl -s -o "${HOME_DIR}/.body" -m 30 -w '%{http_code}' "$@" || true; }
# The request got past the gate: any answer but the gate's own pages (an app
# still starting may answer 503 itself).
past_gate() {
    [[ "$1" != 401 && "$1" != 000 ]] && ! grep -qE "Log in to CANFAR|Cannot check your CANFAR login|does not know its owner" "${HOME_DIR}/.body"
}
# ws <path> [cookie]: the status line of a WebSocket upgrade through :5000.
ws() {
    python3 - "${PORT}" "$1" "${2:-}" <<'PY'
import base64, os, socket, sys
port, path, cookie = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.create_connection(("127.0.0.1", port), timeout=30)
req = (f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\n"
       f"Connection: Upgrade\r\nSec-WebSocket-Key: {base64.b64encode(os.urandom(16)).decode()}\r\n"
       f"Sec-WebSocket-Version: 13\r\nOrigin: http://127.0.0.1:{port}\r\n")
if cookie:
    req += f"Cookie: CADC_SSO={cookie}\r\n"
s.sendall((req + "\r\n").encode())
data = b""
while b"\r\n" not in data:
    chunk = s.recv(4096)
    if not chunk:
        break
    data += chunk
print(data.split(b"\r\n", 1)[0].decode(errors="replace"))
PY
}

c="$(code "${BASE}/_canfar/healthz")"
[[ "${c}" == 200 && "$(cat "${HOME_DIR}/.body")" == ok ]] && pass "health path: 200 ok without a cookie" || fail "health path: ${c}"

c="$(code "${BASE}/")"
if [[ "${c}" == 401 ]] && grep -q "Log in to CANFAR, then reload" "${HOME_DIR}/.body" \
    && grep -q "science-portal" "${HOME_DIR}/.body" && ! grep -q "token=" "${HOME_DIR}/.body"; then
    pass "no cookie: 401 login page, no dsh token"
else
    fail "no cookie: ${c}"
fi
c="$(code -H "Cookie: CADC_SSO=other-cookie" "${BASE}/")"
[[ "${c}" == 401 ]] && pass "another user's login: 401" || fail "another user's login: ${c}"
c="$(code -H "Cookie: CADC_SSO=owner-cookie" "${BASE}/")"
past_gate "${c}" && pass "owner's login: past the gate (${c})" || fail "owner's login: ${c}"

line="$(ws "${WS_PATH}")"
[[ "${line}" == *" 401 "* ]] && pass "WebSocket without a cookie refused (${line})" || fail "WebSocket without a cookie: ${line}"
line="$(ws "${WS_PATH}" other-cookie)"
[[ "${line}" == *" 401 "* ]] && pass "WebSocket with another user's login refused" || fail "WebSocket, other user: ${line}"
# Tools that start on first use (Studio's terminal tab) start on this GET.
code -H "Cookie: CADC_SSO=owner-cookie" "${BASE}${WS_WARM}" >/dev/null
line=""
for _ in $(seq 1 30); do
    line="$(ws "${WS_PATH}" owner-cookie)"
    [[ "${line}" == *" 101 "* ]] && break
    [[ "${WS_101}" == 1 ]] || break
    sleep 2
done
if [[ "${WS_101}" == 1 ]]; then
    [[ "${line}" == *" 101 "* ]] && pass "WebSocket with the owner's login: 101" || fail "WebSocket, owner: ${line}"
else
    [[ "${line}" != *" 401 "* && "${line}" != *" 503 "* ]] \
        && pass "WebSocket with the owner's login passes the gate (${line})" || fail "WebSocket, owner: ${line}"
fi

c="$(docker exec "${NAME}" curl -s -o - -m 30 -w '%{http_code}' http://127.0.0.1:5000/ 2>/dev/null \
    | tee "${HOME_DIR}/.body" | tail -c 3 || true)"
past_gate "${c}" && pass "loopback bypasses the gate (${c})" || fail "loopback: ${c}"

docker rm -f "${STUB}" >/dev/null
c="$(code -H "Cookie: CADC_SSO=fresh-cookie" "${BASE}/")"
[[ "${c}" == 503 ]] && grep -q "Cannot check your CANFAR login" "${HOME_DIR}/.body" \
    && pass "whoami down: 503" || fail "whoami down: ${c}"
c="$(code -H "Cookie: CADC_SSO=owner-cookie" "${BASE}/")"
past_gate "${c}" && pass "owner still in while whoami is down (cached, ${c})" || fail "cached owner: ${c}"

if docker logs "${NAME}" 2>&1 | grep -qE "owner-cookie|other-cookie|fresh-cookie"; then
    fail "a cookie value reached the session log"
else
    pass "no cookie value in the session log"
fi

if (( fails )); then
    docker logs "${NAME}" 2>&1 | tail -20 >&2
    echo "FAIL: owner gate on ${IMAGE}: ${fails} check(s)" >&2
    exit 1
fi
echo "PASS: owner gate on ${IMAGE}"
