#!/bin/bash -e
# Interactive-session smoke on CANFAR (contributed sessions).
#
# Use when headless Skaha jobs stay Pending forever — contributed sessions
# still schedule. Verifies: create → Running → connectURL HTTP healthy.
#
# Usage:
#   ./scripts/test-canfar-session.sh studio 26.08
#   ./scripts/test-canfar-session.sh improc-studio 26.08
#   ./scripts/test-canfar-session.sh specproc-studio 26.08
#   ./scripts/test-canfar-session.sh terminal 26.08
#
# Environment:
#   REGISTRY, OWNER, CANFAR_TEST_TIMEOUT (default 900)
#   CANFAR_SSO_COOKIE  your CANFAR login (the CADC_SSO cookie value from a logged-in
#                      browser). Sessions only open for their owner's login
#                      (docs/SECURITY.md): without it the check stops at the
#                      owner gate (401 login page, health path 200).

IMAGE="${1:?image name required (studio|improc-studio|specproc-studio|terminal|openresearch|openscience|ray-manager)}"
TAG="${2:-${TAG:-latest}}"
OWNER="${OWNER:-astroai}"
REGISTRY="${REGISTRY:-images.canfar.net}"
TIMEOUT="${CANFAR_TEST_TIMEOUT:-900}"
# canfar create can time out client-side while Skaha still accepts the session
# (especially on cold image pulls). Cap at the CLI max (≤300s); the wait loop
# below still uses TIMEOUT for Running/HTTP readiness.
# CLI rejects values >300 (pydantic le=300); clamp so a large wait TIMEOUT never breaks create.
_raw_ct="${CANFAR_TIMEOUT:-300}"
if [[ "${_raw_ct}" -gt 300 ]]; then
    echo "Warning: CANFAR_TIMEOUT=${_raw_ct} exceeds CLI max 300; clamping." >&2
    _raw_ct=300
fi
export CANFAR_TIMEOUT="${_raw_ct}"
FULL_IMAGE="${REGISTRY}/${OWNER}/${IMAGE}:${TAG}"
TAG_SAFE="$(printf '%s' "${TAG}" | tr '.:/+' '-' | tr -cd 'a-zA-Z0-9-')"
SESSION_NAME="astroai-sess-${IMAGE}-${TAG_SAFE}-$(date -u +%Y%m%d%H%M%S)"
SESSION_ID=""
FAILURES=0

KIND=contributed
# Requests to the session carry the owner's CANFAR login when given.
scurl() {
    if [[ -n "${CANFAR_SSO_COOKIE:-}" ]]; then
        curl -sk -b "CADC_SSO=${CANFAR_SSO_COOKIE}" "$@"
    else
        curl -sk "$@"
    fi
}
GATED=1
[[ "${IMAGE}" == "ray-manager" ]] && GATED=0  # token auth of its own

# Ray manager runs Ray head + Dashboard — needs ≥8 GiB (see RAY.md / OPERATORS).
CPU="${CANFAR_TEST_CPU:-1}"
MEMORY="${CANFAR_TEST_MEMORY:-2}"
if [[ "${IMAGE}" == "ray-manager" ]]; then
    CPU="${CANFAR_TEST_CPU:-2}"
    MEMORY="${CANFAR_TEST_MEMORY:-8}"
fi

cleanup() {
    if [[ -n "${SESSION_ID:-}" ]]; then
        echo ""
        echo "Deleting test session ${SESSION_ID}..."
        canfar delete --force "${SESSION_ID}" 2>/dev/null || true
    fi
    # Belt-and-braces: kill any session still matching SESSION_NAME — covers the
    # rare case where both the (ID:...) parser and the name probe above missed
    # (e.g. Skaha catalog race) and an orphan would otherwise stay alive and
    # consume the user's 3-session quota.
    local orphan_id
    orphan_id="$(canfar ps -a -o json 2>/dev/null | python3 -c "
import json, sys
raw = sys.stdin.read().strip()
for m in ('[', '{'):
    i = raw.find(m)
    if i >= 0:
        raw = raw[i:]
        break
try:
    rows = json.loads(raw)
except json.JSONDecodeError:
    raise SystemExit(0)
if isinstance(rows, dict):
    rows = [rows]
for r in rows:
    if r.get('name') == sys.argv[1]:
        print(r.get('id') or '')
        break
" "${SESSION_NAME}" 2>/dev/null || true)"
    if [[ -n "${orphan_id}" && "${orphan_id}" != "${SESSION_ID:-}" ]]; then
        echo "Deleting orphan session ${orphan_id} (name match)..."
        canfar delete --force "${orphan_id}" 2>/dev/null || true
    fi
}
trap cleanup EXIT

connect_url_for() {
    local sid="$1"
    canfar info "${sid}" 2>/dev/null | python3 -c '
import re, sys
text = sys.stdin.read()
m = re.search(r"Connect URL\s+(\S+)", text)
print(m.group(1) if m else "")
'
}

echo "CANFAR ${KIND} session smoke"
echo "  image:   ${FULL_IMAGE}"
echo "  name:    ${SESSION_NAME}"
echo "  timeout: ${TIMEOUT}s"
echo ""

if ! canfar auth show >/dev/null 2>&1; then
    echo "canfar is not authenticated. Run: canfar login" >&2
    exit 1
fi
# auth show stays exit-0 on expired x509 — refuse before create.
if canfar ps 2>&1 | grep -Eiq 'auth.*(expired|Authenticate with canfar login)'; then
    echo "canfar auth expired. Run: canfar login" >&2
    canfar auth show 2>&1 | head -20 || true
    exit 1
fi

# Capture create output without `|| \` under `set -e` — failed creates often
# still land in Skaha, and fragile `||` continuations have mis-executed the
# canfar banner (`@canfar`) as a shell command when CREATE_OUT was replayed.
# A tag Harbor has not labelled yet (a release candidate) is "unknown" to Skaha:
# launch it with the registry credential (CANFAR_REGISTRY__USERNAME/SECRET).
PRIVATE=()
[[ -n "${CANFAR_REGISTRY__USERNAME:-}" && -n "${CANFAR_REGISTRY__SECRET:-}" ]] && PRIVATE=(--private)
set +e
CREATE_OUT="$(canfar create "${PRIVATE[@]}" --name "${SESSION_NAME}" --cpu "${CPU}" \
    --memory "${MEMORY}" "${KIND}" "${FULL_IMAGE}" 2>&1)"
CREATE_RC=$?
set -e
if [[ "${CREATE_RC}" -ne 0 ]]; then
    echo "Warning: canfar create exited ${CREATE_RC} — will probe by name." >&2
fi
printf '%s\n' "${CREATE_OUT}"

SESSION_ID="$(
    printf '%s\n' "${CREATE_OUT}" \
        | tr -d '\r' \
        | tr '\n' ' ' \
        | sed -n 's/.*(ID:[[:space:]]*\([^)]*\)).*/\1/p' \
        | awk '{print $1}'
)"
# canfar create's (ID:...) parser can miss on slow Skaha responses (the CLI
# may even exit non-zero with "No session IDs returned"), but Skaha usually
# still accepts the session. Probe by name as a fallback — mirrors
# test-canfar.sh / test-canfar-ray.sh so we never leave Skaha-created
# orphans behind that would consume the user's 3-session quota.
#
# Catalog lag is common after a client-side create timeout: retry the name
# probe with backoff before declaring failure.
resolve_session_id_by_name() {
    canfar ps -a -o json 2>/dev/null | python3 -c "
import json, sys
raw = sys.stdin.read().strip()
for m in ('[', '{'):
    i = raw.find(m)
    if i >= 0:
        raw = raw[i:]
        break
try:
    rows = json.loads(raw)
except json.JSONDecodeError:
    raise SystemExit(0)
if isinstance(rows, dict):
    rows = [rows]
for r in rows:
    if r.get('name') == sys.argv[1]:
        print(r.get('id') or '')
        break
" "${SESSION_NAME}" 2>/dev/null || true
}
if [[ -z "${SESSION_ID}" ]]; then
    for _try in 1 2 3 4 5 6; do
        SESSION_ID="$(resolve_session_id_by_name)"
        if [[ -n "${SESSION_ID}" ]]; then
            echo "Resolved session ID via name probe (attempt ${_try}): ${SESSION_ID}"
            break
        fi
        sleep $(( _try * 2 ))
    done
fi
if [[ -z "${SESSION_ID}" ]]; then
    echo "Could not resolve session ID for ${SESSION_NAME}." >&2
    exit 1
fi

echo "Session ID: ${SESSION_ID}"
echo "Waiting for Running..."

deadline=$((SECONDS + TIMEOUT))
status=""
while (( SECONDS < deadline )); do
    status="$(canfar ps -o json 2>/dev/null | python3 -c "
import json, sys
sid = sys.argv[1]
raw = sys.stdin.read().strip()
if not raw:
    raise SystemExit(0)
for marker in ('[', '{'):
    idx = raw.find(marker)
    if idx >= 0:
        raw = raw[idx:]
        break
rows = json.loads(raw)
if isinstance(rows, dict):
    rows = [rows]
for row in rows:
    if row.get('id') == sid:
        print(row.get('status', ''))
        break
" "${SESSION_ID}" 2>/dev/null || true)"
    case "${status}" in
        Running)
            echo "Session Running."
            break
            ;;
        Failed|Error|Terminating|Succeeded|Completed)
            echo "Unexpected terminal status: ${status}" >&2
            break
            ;;
    esac
    sleep 10
done

if [[ "${status}" != "Running" ]]; then
    echo "Session did not become Running (status=${status:-timeout})." >&2
    canfar logs "${SESSION_ID}" 2>&1 | tail -40 || true
    FAILURES=$((FAILURES + 1))
    exit ${FAILURES}
fi

URL="$(connect_url_for "${SESSION_ID}")"
if [[ -z "${URL}" ]]; then
    echo "No connect URL on Running session." >&2
    FAILURES=$((FAILURES + 1))
    exit ${FAILURES}
fi
echo "Connect URL: ${URL}"

if [[ "${GATED}" == 1 && -z "${CANFAR_SSO_COOKIE:-}" ]]; then
    # No login: the owner gate must answer (health 200, root 401 login page).
    _gate_body="$(mktemp)"
    _health="000"
    _gate_deadline=$((SECONDS + ${SMOKE_HTTP_WAIT:-120}))
    while (( SECONDS < _gate_deadline )); do
        _health="$(curl -sk -o /dev/null -w '%{http_code}' --max-time 30 "${URL%/}/_canfar/healthz" || true)"
        [[ "${_health}" == 200 ]] && break
        sleep 5
    done
    _root="$(curl -sk -o "${_gate_body}" -w '%{http_code}' --max-time 30 "${URL}" || true)"
    if [[ "${_health}" == 200 && "${_root}" == 401 ]] && grep -q "Log in to CANFAR" "${_gate_body}"; then
        echo "Owner gate up: health 200, root 401 without a login."
        echo "Set CANFAR_SSO_COOKIE to run the tab checks."
    else
        echo "Owner gate check failed (health ${_health}, root ${_root})." >&2
        FAILURES=$((FAILURES + 1))
    fi
    rm -f "${_gate_body}"
fi

# Give the app time after Running for health (Ray manager starts Ray head first).
_http_deadline=$((SECONDS + ${SMOKE_HTTP_WAIT:-120}))
HTTP_CODE="000"
[[ "${GATED}" == 1 && -z "${CANFAR_SSO_COOKIE:-}" ]] && _http_deadline=0
while (( SECONDS < _http_deadline )); do
    HTTP_CODE="$(scurl -o /dev/null -w '%{http_code}' --max-time 30 "${URL}" || true)"
    case "${HTTP_CODE}" in
        200|301|302|303|307|308) break ;;
    esac
    sleep 5
done
echo "HTTP ${HTTP_CODE} from connect URL"

if [[ "${GATED}" == 1 && -z "${CANFAR_SSO_COOKIE:-}" ]]; then
    HTTP_CODE=skip
fi
case "${HTTP_CODE}" in
    skip) ;;
    200|301|302|303|307|308)
        echo "Root connect URL healthy (${HTTP_CODE})."
        ;;
    *)
        echo "HTTP check failed (${HTTP_CODE})." >&2
        canfar logs "${SESSION_ID}" 2>&1 | tail -60 || true
        FAILURES=$((FAILURES + 1))
        ;;
esac

# Minimum post-push bar: session Running + connect URL healthy + no boot fatals.
# Pull logs once and scan; surface the tail on any hit so operators can act.
LOGS="$(mktemp)"
canfar logs "${SESSION_ID}" 2>&1 | tee "${LOGS}" >/dev/null || true
if [[ ! -s "${LOGS}" ]]; then
    echo "Warning: empty session logs (Skaha lag?); re-fetching..." >&2
    sleep 5
    canfar logs "${SESSION_ID}" 2>&1 | tee "${LOGS}" >/dev/null || true
fi
echo "--- session logs (tail) ---"
tail -80 "${LOGS}" || true
echo "--- end logs ---"

# Shared fatal patterns (any image).
if grep -Eiq \
    'FATAL:|Traceback \(most recent call last\)|panic:|oom-kill|Out of memory|dsh not ready|exited early|cannot prepare' \
    "${LOGS}"; then
    echo "Session logs contain fatal/boot errors." >&2
    FAILURES=$((FAILURES + 1))
fi

# studio: token redirect path must be armed (Skaha Connect omits ?token=).
if [[ ( "${GATED}" == 0 || -n "${CANFAR_SSO_COOKIE:-}" ) && "${IMAGE}" == *studio ]]; then
    # The supervisor logs the capture a few seconds after the services start.
    for _ in $(seq 1 18); do
        grep -q 'dsh web token captured for Skaha Connect redirect' "${LOGS}" && break
        sleep 5
        canfar logs "${SESSION_ID}" >"${LOGS}" 2>&1 || true
    done
    if ! grep -q 'dsh web token captured for Skaha Connect redirect' "${LOGS}"; then
        echo "Studio logs missing dsh web token capture — Connect URL will 401." >&2
        FAILURES=$((FAILURES + 1))
    fi
    # Follow one hop: bare Connect URL should 302 to ?token= (proxy), then leave
    # the SPA alone (cookie / further redirects are browser-side).
    if [[ "${HTTP_CODE}" == "302" || "${HTTP_CODE}" == "303" ]]; then
        loc="$(scurl -o /dev/null -w '%{redirect_url}' --max-time 30 "${URL}" || true)"
        echo "Studio redirect Location: ${loc}"
        if [[ "${loc}" != *token=* ]]; then
            echo "Studio 302 Location missing token= (got: ${loc})." >&2
            FAILURES=$((FAILURES + 1))
        fi
    fi
fi
rm -f "${LOGS}"

# studio: tab strip on the Chat page, Terminal and Settings tabs answer.
if [[ ( "${GATED}" == 0 || -n "${CANFAR_SSO_COOKIE:-}" ) && "${FAILURES}" -eq 0 && "${IMAGE}" == *studio ]]; then
    BASE="${URL%/}"
    # Browse like a browser: keep the cookie the ?token= hop sets, and send
    # Sec-Fetch-Dest. A new session's first visit opens the Lab checklist, so
    # load the root twice and check the Chat page from the second load.
    JAR="$(mktemp)"
    scurl -L -c "${JAR}" -b "${JAR}" -H 'Sec-Fetch-Dest: document' -o /dev/null \
        --max-time 30 "${URL}" || true
    ROOT_HTML="$(scurl -L -c "${JAR}" -b "${JAR}" -H 'Sec-Fetch-Dest: document' \
        --max-time 30 "${URL}" || true)"
    rm -f "${JAR}"
    if ! grep -q 'astroai-tabs-config' <<<"${ROOT_HTML}"; then
        echo "Studio tab strip missing from the Chat page." >&2
        FAILURES=$((FAILURES + 1))
    fi
    for tab in terminal lab; do
        code="$(scurl -L -o /dev/null -w '%{http_code}' --max-time 30 "${BASE}/${tab}/" || true)"
        echo "Studio /${tab}/ HTTP ${code}"
        if [[ "${code}" != "200" ]]; then
            echo "Studio /${tab}/ check failed." >&2
            FAILURES=$((FAILURES + 1))
        fi
    done
fi

# openresearch: AstroAI hub at /astroai-agents/ + ghostty at /astroai-terminal/
if [[ ( "${GATED}" == 0 || -n "${CANFAR_SSO_COOKIE:-}" ) && "${FAILURES}" -eq 0 && "${IMAGE}" == "openresearch" ]]; then
    BASE="${URL%/}"
    HUB_HTML="$(mktemp)"
    HUB_JSON="$(mktemp)"
    hub_code="$(scurl -o "${HUB_HTML}" -w '%{http_code}' --max-time 30 "${BASE}/astroai-agents/" || true)"
    echo "Hub HTML HTTP ${hub_code}"
    if [[ "${hub_code}" != "200" ]] || ! grep -qi 'AstroAI' "${HUB_HTML}"; then
        echo "AstroAI hub page check failed." >&2
        FAILURES=$((FAILURES + 1))
    fi
    if ! grep -q 'back-link' "${HUB_HTML}"; then
        echo "AstroAI hub missing Back link." >&2
        FAILURES=$((FAILURES + 1))
    fi
    ROOT_HTML="$(scurl --max-time 20 "${URL}" || true)"
    if ! grep -q 'astroai-agents-chip' <<<"${ROOT_HTML}"; then
        echo "AstroAI chip missing from root HTML." >&2
        FAILURES=$((FAILURES + 1))
    fi
    if ! grep -q 'astroai-terminal-chip' <<<"${ROOT_HTML}"; then
        echo "Terminal chip missing from root HTML." >&2
        FAILURES=$((FAILURES + 1))
    fi
    if ! grep -q 'astroai-compute-chip' <<<"${ROOT_HTML}"; then
        echo "Compute chip missing from root HTML." >&2
        FAILURES=$((FAILURES + 1))
    fi
    term_code="$(scurl -o /dev/null -w '%{http_code}' --max-time 20 "${BASE}/astroai-terminal/" || true)"
    echo "Terminal HTML HTTP ${term_code}"
    if [[ "${term_code}" != "200" ]]; then
        echo "ghostty-web /astroai-terminal/ check failed." >&2
        FAILURES=$((FAILURES + 1))
    fi
    report_code="$(scurl -o "${HUB_JSON}" -w '%{http_code}' --max-time 90 "${BASE}/astroai-agents/api/report" || true)"
    echo "Hub /api/report HTTP ${report_code}"
    if [[ "${report_code}" != "200" ]] || ! python3 -c "import json; json.load(open('${HUB_JSON}'))" 2>/dev/null; then
        echo "Hub /api/report check failed." >&2
        FAILURES=$((FAILURES + 1))
    fi
    platform_code="$(scurl -o "${HUB_JSON}" -w '%{http_code}' --max-time 60 "${BASE}/astroai-agents/api/platform" || true)"
    echo "Hub /api/platform HTTP ${platform_code}"
    if [[ "${platform_code}" != "200" ]] || ! python3 -c "import json; d=json.load(open('${HUB_JSON}')); assert 'ray' in d and 'canfar' in d" 2>/dev/null; then
        echo "Hub /api/platform check failed." >&2
        FAILURES=$((FAILURES + 1))
    fi
    addons_code="$(scurl -o "${HUB_JSON}" -w '%{http_code}' --max-time 60 "${BASE}/astroai-agents/api/addons?tag=lean" || true)"
    echo "Hub /api/addons HTTP ${addons_code}"
    if [[ "${addons_code}" != "200" ]] || ! python3 -c "import json; d=json.load(open('${HUB_JSON}')); assert 'addons' in d" 2>/dev/null; then
        echo "Hub /api/addons check failed." >&2
        FAILURES=$((FAILURES + 1))
    fi
    rm -f "${HUB_HTML}" "${HUB_JSON}"
fi

# openscience: server up behind the proxy, workspace HTML rewritten, hub mounted
if [[ ( "${GATED}" == 0 || -n "${CANFAR_SSO_COOKIE:-}" ) && "${FAILURES}" -eq 0 && "${IMAGE}" == "openscience" ]]; then
    BASE="${URL%/}"
    os_up=0
    for _ in $(seq 1 30); do
        if scurl --max-time 10 "${BASE}/__astroai/health" \
            | python3 -c "import json,sys; assert json.load(sys.stdin)['openscience']" 2>/dev/null; then
            os_up=1
            break
        fi
        sleep 5
    done
    echo "OpenScience server up: ${os_up}"
    if [[ "${os_up}" != "1" ]]; then
        echo "OpenScience did not come up behind the proxy." >&2
        FAILURES=$((FAILURES + 1))
    fi
    ROOT_HTML="$(scurl --max-time 20 "${BASE}/" || true)"
    for want in '__astroai/boot.js' 'astroai-agents-chip' 'astroai-compute-chip'; do
        if ! grep -q "${want}" <<<"${ROOT_HTML}"; then
            echo "OpenScience root HTML missing ${want}." >&2
            FAILURES=$((FAILURES + 1))
        fi
    done
    health_code="$(scurl -o /dev/null -w '%{http_code}' --max-time 20 "${BASE}/global/health" || true)"
    echo "OpenScience /global/health HTTP ${health_code}"
    [[ "${health_code}" == "200" ]] || FAILURES=$((FAILURES + 1))
    hub_code="$(scurl -o /dev/null -w '%{http_code}' --max-time 30 "${BASE}/astroai-agents/" || true)"
    echo "Hub HTML HTTP ${hub_code}"
    [[ "${hub_code}" == "200" ]] || FAILURES=$((FAILURES + 1))
fi

if [[ "${FAILURES}" -eq 0 ]]; then
    echo "CANFAR ${KIND} session smoke passed for ${FULL_IMAGE}."
fi

exit ${FAILURES}
