#!/bin/bash -e
# Marimo reactive notebooks on port 5000.
# Seed starter.py once, then open it so new users land in the guide notebook
# (cwd remains WORK/notebooks for File > Open / symlinks).

export ASTROAI_SESSION_KIND="${ASTROAI_SESSION_KIND:-marimo}"
source /cadc/common-init.sh

# Shared OpenRouter key (and gh token hook) before marimo starts — same store
# agents use via ~/.canfar/lab/.env + agent-env.sh.
if [[ -f "${HOME}/.canfar/lab/agent-env.sh" ]]; then
    # shellcheck disable=SC1091
    source "${HOME}/.canfar/lab/agent-env.sh"
elif [[ -f "${HOME}/.canfar/lab/.env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source "${HOME}/.canfar/lab/.env"
    set +a
fi

# common-init cds to the session work root (WORK).
NOTEBOOKS_DIR="$(pwd)/notebooks"
mkdir -p "${NOTEBOOKS_DIR}"

STARTER_SRC="/opt/astroai/notebooks/starter.py"
STARTER_DST="${NOTEBOOKS_DIR}/starter.py"
# Seed once — never overwrite student edits.
if [[ -f "${STARTER_SRC}" && ! -e "${STARTER_DST}" ]]; then
    cp "${STARTER_SRC}" "${STARTER_DST}"
fi

# Convenience symlinks so File > Open and the file browser widget can reach
# session storage ($WORK, /scratch) and persistent storage (/arc) in one click.
ln -sfn /scratch "${NOTEBOOKS_DIR}/📁_scratch" 2>/dev/null || true
ln -sfn "${WORK:-${SCRATCH:-/scratch}/src}" "${NOTEBOOKS_DIR}/📁_work" 2>/dev/null || true
ln -sfn /arc "${NOTEBOOKS_DIR}/📁_arc" 2>/dev/null || true

cd "${NOTEBOOKS_DIR}"

# Ensure marimo AI config exists with OpenRouter API key (canfar-lab agent setup marimo).
# Non-destructive: only creates/seeds ~/.marimo.toml on first launch; never overwrites.
# Also persists any discovered key into ~/.canfar/lab/.env for agent CLIs.
if command -v canfar-lab >/dev/null 2>&1; then
    canfar-lab --yes agent setup marimo 2>/dev/null || true
fi

# Prefer opening the starter notebook for a guided first screen. If the user
# already has other notebooks in this folder, open the directory home instead.
MARIMO_TARGET="."
if [[ -f "${STARTER_DST}" ]]; then
    other_notebooks=0
    for f in "${NOTEBOOKS_DIR}"/*.py; do
        [[ -e "${f}" ]] || continue
        [[ "$(basename "${f}")" == "starter.py" ]] && continue
        other_notebooks=$((other_notebooks + 1))
    done
    if [[ "${other_notebooks}" -eq 0 ]]; then
        MARIMO_TARGET="starter.py"
    fi
fi

# CANFAR contributed ingress strips /session/contrib/<id> before forwarding
# (same as terminal). Do not pass --base-url here — marimo would only serve under
# that prefix and the proxied request for / would 404.

MARIMO_INTERNAL_PORT="${ASTROAI_MARIMO_INTERNAL_PORT:-2718}"
export ASTROAI_PUBLIC_PORT=5000
export ASTROAI_BACKEND_HOST=127.0.0.1
export ASTROAI_BACKEND_PORT="${MARIMO_INTERNAL_PORT}"
export ASTROAI_TAB_FALLBACK="AstroAI Marimo"

cleanup() {
    local rc=$?
    astroai_boot_log "session:exit rc=${rc}"
    kill "${PROXY_PID:-}" "${MARIMO_PID:-}" 2>/dev/null || true
    wait "${PROXY_PID:-}" "${MARIMO_PID:-}" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 143' TERM  # exit runs the EXIT trap once; returning would resume the script
trap 'exit 130' INT

# Bind :5000 immediately so Skaha/healthcheck do not race the marimo wait loop.
# Kernel traffic (WebSocket /ws) is spliced by the proxy.
astroai_boot_log "html-proxy :5000 → 127.0.0.1:${MARIMO_INTERNAL_PORT}"
python3 /opt/astroai/lib/astroai-html-proxy.py &
PROXY_PID=$!

astroai_boot_log "exec marimo (internal :${MARIMO_INTERNAL_PORT}, public :5000)"
marimo --log-level warn edit \
    --no-token \
    --port "${MARIMO_INTERNAL_PORT}" \
    --host 127.0.0.1 \
    --skip-update-check \
    --headless \
    "${MARIMO_TARGET}" &
MARIMO_PID=$!

_marimo_ready=0
for _ in $(seq 1 90); do
    if curl -fsS "http://127.0.0.1:${MARIMO_INTERNAL_PORT}/" >/dev/null 2>&1; then
        _marimo_ready=1
        break
    fi
    if ! kill -0 "${MARIMO_PID}" 2>/dev/null; then
        astroai_boot_log "marimo exited early (before ready)"
        exit 1
    fi
    sleep 0.5
done
if [[ "${_marimo_ready}" != "1" ]]; then
    astroai_boot_log "marimo not ready on :${MARIMO_INTERNAL_PORT} within 90s"
    exit 1
fi
if ! kill -0 "${PROXY_PID}" 2>/dev/null; then
    astroai_boot_log "html-proxy exited early"
    exit 1
fi

astroai_boot_log "marimo ready, waiting"
wait -n "${MARIMO_PID}" "${PROXY_PID}"
exit $?
