#!/bin/bash
# Owner gate on a contributed image's :5000 front (docs/SECURITY.md), against
# a stub CADC whoami and login: no cookie and another user's cookie get the
# login form (401); the form refuses a wrong password and other users, and the
# owner's password gives a session cookie that gets through (HTTP and
# WebSocket); a CADC_SSO cookie still works; loopback bypasses the gate; the
# health path answers without a cookie; whoami down gives 503.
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
# Stub CADC: whoami knows owner-cookie (the owner), other-cookie (someone
# else) and the Bearer token owner-token; login gives owner-token for
# testuser / owner-pass-123, else 401.
# shellcheck disable=SC2016
docker run -d --name "${STUB}" --network "${NET}" --network-alias whoami \
    --entrypoint python3 "${FULL_IMAGE}" -c '
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs
USERS = {"owner-cookie": "testuser", "other-cookie": "someoneelse"}
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        f = parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        ok = f.get("username") == ["testuser"] and f.get("password") == ["owner-pass-123"]
        body = b"owner-token" if ok else b""
        self.send_response(200 if ok else 401)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        v = (self.headers.get("Cookie") or "").partition("CADC_SSO=")[2]
        if self.headers.get("Authorization") == "Bearer owner-token":
            v = "owner-cookie"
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
    -e CANFAR_LOGIN_URL=http://whoami:8080/ac/login \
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
# ws <path> [cookie header]: the status line of a WebSocket upgrade through :5000.
ws() {
    python3 - "${PORT}" "$1" "${2:-}" <<'PY'
import base64, os, socket, sys
port, path, cookie = int(sys.argv[1]), sys.argv[2], sys.argv[3]
s = socket.create_connection(("127.0.0.1", port), timeout=30)
req = (f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\n"
       f"Connection: Upgrade\r\nSec-WebSocket-Key: {base64.b64encode(os.urandom(16)).decode()}\r\n"
       f"Sec-WebSocket-Version: 13\r\nOrigin: http://127.0.0.1:{port}\r\n")
if cookie:
    req += f"Cookie: {cookie}\r\n"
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

PFX=/session/contrib/gate01
c="$(code "${BASE}${PFX}/")"
if [[ "${c}" == 401 ]] && grep -q 'name="password"' "${HOME_DIR}/.body" \
    && grep -q "action=\"${PFX}/_canfar/login\"" "${HOME_DIR}/.body" && ! grep -q "token=" "${HOME_DIR}/.body"; then
    pass "no cookie: 401 login form, no dsh token"
else
    fail "no cookie: ${c}"
fi
# login <user> <password>: status; headers in .hdr.
login() {
    curl -s -o "${HOME_DIR}/.body" -D "${HOME_DIR}/.hdr" -m 30 -w '%{http_code}' \
        -H "Origin: ${BASE}" -H "X-Forwarded-Proto: https" \
        --data-urlencode "username=$1" --data-urlencode "password=$2" \
        --data-urlencode "next=${PFX}/" "${BASE}${PFX}/_canfar/login" || true
}
c="$(login testuser wrong-pass)"
[[ "${c}" == 401 ]] && grep -q "Wrong username or password" "${HOME_DIR}/.body" \
    && ! grep -qi "^set-cookie" "${HOME_DIR}/.hdr" && pass "login, wrong password: 401" || fail "login, wrong password: ${c}"
c="$(login someoneelse whatever)"
[[ "${c}" == 403 ]] && pass "login as another user: 403" || fail "login as another user: ${c}"
c="$(login testuser owner-pass-123)"
GATE_COOKIE="$(grep -i '^set-cookie: canfar_gate=' "${HOME_DIR}/.hdr" | head -1 | sed 's/^[^:]*: //; s/;.*//' | tr -d '\r')"
if [[ "${c}" == 303 && -n "${GATE_COOKIE}" ]] && grep -qi "^set-cookie:.*Path=${PFX};.*HttpOnly" "${HOME_DIR}/.hdr" \
    && grep -qi "^location: ${PFX}/" "${HOME_DIR}/.hdr"; then
    pass "login, owner's password: 303 + session cookie"
else
    fail "login, owner's password: ${c}"
fi
c="$(code -H "Cookie: ${GATE_COOKIE}" "${BASE}${PFX}/")"
past_gate "${c}" && pass "session cookie: past the gate (${c})" || fail "session cookie: ${c}"
c="$(code -H "Cookie: canfar_gate=forged-value" "${BASE}${PFX}/")"
[[ "${c}" == 401 ]] && pass "forged session cookie: 401" || fail "forged session cookie: ${c}"
c="$(code -H "Cookie: CADC_SSO=other-cookie" "${BASE}/")"
[[ "${c}" == 401 ]] && pass "another user's login: 401" || fail "another user's login: ${c}"
c="$(code -H "Cookie: CADC_SSO=owner-cookie" "${BASE}/")"
past_gate "${c}" && pass "owner's login: past the gate (${c})" || fail "owner's login: ${c}"

line="$(ws "${WS_PATH}")"
[[ "${line}" == *" 401 "* ]] && pass "WebSocket without a cookie refused (${line})" || fail "WebSocket without a cookie: ${line}"
line="$(ws "${WS_PATH}" CADC_SSO=other-cookie)"
[[ "${line}" == *" 401 "* ]] && pass "WebSocket with another user's login refused" || fail "WebSocket, other user: ${line}"
# Tools that start on first use (Studio's terminal tab) start on this GET.
code -H "Cookie: CADC_SSO=owner-cookie" "${BASE}${WS_WARM}" >/dev/null
line=""
for _ in $(seq 1 30); do
    line="$(ws "${WS_PATH}" CADC_SSO=owner-cookie)"
    [[ "${line}" == *" 101 "* ]] && break
    [[ "${WS_101}" == 1 ]] || break
    sleep 2
done
if [[ "${WS_101}" == 1 ]]; then
    [[ "${line}" == *" 101 "* ]] && pass "WebSocket with the owner's login: 101" || fail "WebSocket, owner: ${line}"
    line="$(ws "${WS_PATH}" "${GATE_COOKIE}")"
    [[ "${line}" == *" 101 "* ]] && pass "WebSocket with the session cookie: 101" || fail "WebSocket, session cookie: ${line}"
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

GATE_VALUE="${GATE_COOKIE#canfar_gate=}"
if docker logs "${NAME}" 2>&1 | grep -qE "owner-cookie|other-cookie|fresh-cookie|owner-pass-123|wrong-pass|owner-token|${GATE_VALUE:-no-gate-cookie}"; then
    fail "a cookie, password or token reached the session log"
else
    pass "no cookie, password or token in the session log"
fi

if (( fails )); then
    docker logs "${NAME}" 2>&1 | tail -20 >&2
    echo "FAIL: owner gate on ${IMAGE}: ${fails} check(s)" >&2
    exit 1
fi
echo "PASS: owner gate on ${IMAGE}"
