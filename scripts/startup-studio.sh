#!/bin/bash -e
# CANFAR Studio (astroai/studio): dsh (Chat tab), ghostty-web (Terminal tab),
# JupyterLab, marimo and VS Code (started the first time their tab is opened) and
# `canfar lab web` (Settings tab) behind studio-canfar-proxy.py on :5000.
# Routes and tabs: /opt/astroai/studio/tabs.json.

export ASTROAI_SESSION_KIND="${ASTROAI_SESSION_KIND:-studio}"
export PATH="/opt/canfar/bin:/opt/astroai/bin:${PATH}"
export ASTROAI_STUDIO_PORT="${ASTROAI_STUDIO_PORT:-5000}"
export DSH_PORT="${DSH_PORT:-3080}"
export CANFAR_LAB_WEB_PORT="${CANFAR_LAB_WEB_PORT:-4792}"
export ASTROAI_TERMINAL_PORT="${ASTROAI_TERMINAL_PORT:-4793}"
export ASTROAI_JUPYTER_PORT="${ASTROAI_JUPYTER_PORT:-8888}"
export ASTROAI_VSCODE_PORT="${ASTROAI_VSCODE_PORT:-8080}"
export ASTROAI_MARIMO_PORT="${ASTROAI_MARIMO_PORT:-2718}"
export ASTROAI_TAB_TITLE="${ASTROAI_TAB_TITLE:-CANFAR Studio}"

# Per-session state on scratch (dies with the session; Settings snapshots carry it to /arc).
# shellcheck disable=SC1091
source /opt/astroai/lib/astroai-env-common.sh
_root="$(astroai_session_state_root)"
_dsh_state="${_root}/.dsh-$(astroai_user_name)"
mkdir -p "${_dsh_state}/logs" "${_dsh_state}/tmp" "${_dsh_state}/pnpm-store" "${_dsh_state}/pnpm-home" \
    "${_dsh_state}/tools"
# The proxy drops tools/<id> when a tab with "start" is first opened; the loop
# below starts it. The Terminal is always on.
touch "${_dsh_state}/tools/terminal"
export ASTROAI_STUDIO_STATE="${_dsh_state}"
export npm_config_store_dir="${_dsh_state}/pnpm-store" PNPM_HOME="${_dsh_state}/pnpm-home"
export TMPDIR="${_dsh_state}/tmp"
# The image's pnpm, in a writable copy: corepack downloads the pnpm a project
# pins (packageManager) into COREPACK_HOME, and /opt/corepack is read-only.
if [[ -d /opt/corepack && ! -d "${_dsh_state}/corepack" ]]; then
    cp -a /opt/corepack "${_dsh_state}/corepack.tmp" 2>/dev/null \
        && mv "${_dsh_state}/corepack.tmp" "${_dsh_state}/corepack"
fi
[[ -d "${_dsh_state}/corepack" ]] && export COREPACK_HOME="${_dsh_state}/corepack"
export ASTROAI_DSH_TOKEN_FILE="${_dsh_state}/dsh-web-token"
_dsh_log="${_dsh_state}/logs/dsh.log"
_lab_log="${_dsh_state}/logs/lab-web.log"
rm -f "${ASTROAI_DSH_TOKEN_FILE}"
: >"${_dsh_log}"

# One bearer per session, known to the proxy and `canfar lab web` only (dsh and
# the tools start without it). It keeps other processes off :4792 directly; the
# proxy on :5000 adds it to every /lab/ request it forwards.
# Not exported: passed to those two only.
_lab_token="$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')"

# Bind :5000 before common-init: a slow /arc walk must not fail Skaha liveness.
_start_proxy() {
    CANFAR_LAB_WEB_TOKEN="${_lab_token}" python3 /opt/astroai/lib/studio-canfar-proxy.py >>"${_dsh_state}/logs/proxy.log" 2>&1 &
    PROXY_PID=$!
}
_start_proxy

declare -A TOOL_PID=() TOOL_STARTED=() TOOL_FAILS=()
cleanup() {
    astroai_boot_log "studio: session exit rc=$?" 2>/dev/null || true
    # canfar lab web takes a last snapshot on TERM (bounded by CANFAR_LAB_EXIT_SAVE_SEC):
    # signal it first, then the rest, then wait for all of them.
    kill "${LAB_PID:-}" 2>/dev/null || true
    local pid
    for pid in "${TOOL_PID[@]}" "${DSH_PID:-}"; do
        [[ -n "${pid}" ]] && { kill -- "-${pid}" 2>/dev/null || kill "${pid}" 2>/dev/null || true; }
    done
    kill "${PROXY_PID:-}" 2>/dev/null || true
    wait "${LAB_PID:-}" "${PROXY_PID:-}" "${DSH_PID:-}" "${TOOL_PID[@]}" 2>/dev/null || true
}
# Set before the slow boot steps so a stop is never ignored.
trap cleanup EXIT
trap 'exit 143' TERM  # exit runs the EXIT trap; returning would re-enter the loop
trap 'exit 130' INT

# shellcheck disable=SC1091
source /cadc/common-init.sh
astroai_boot_log "studio: proxy :${ASTROAI_STUDIO_PORT} pid=${PROXY_PID}, state=${_dsh_state}"

# Code folder: chosen in Settings and kept in ~/.canfar/lab/workspace.json
# ($SCRATCH/src until the user picks ~/src or their own folder).
# Variables a new code or cache folder changes; cleared before re-exporting so
# inherited values do not pin the old paths.
_path_vars=(SRCDIR WORK CANFAR_LAB_RUNTIME_ROOT UV_CACHE_DIR PIP_CACHE_DIR NPM_CONFIG_CACHE
    npm_config_cache PIXI_CACHE_DIR RATTLER_CACHE_DIR MAMBA_PKGS_DIRS CONDA_PKGS_DIRS
    UV_PYTHON_INSTALL_DIR UV_TOOL_DIR PIXI_HOME MAMBA_ROOT_PREFIX HF_HOME TRANSFORMERS_CACHE
    HF_DATASETS_CACHE TORCH_HOME MPLCONFIGDIR XDG_CACHE_HOME XDG_DATA_HOME XDG_STATE_HOME
    PUPPETEER_CACHE_DIR CODEX_SQLITE_HOME HERMES_HOME)
# The image's own PYTHONPATH: env export prepends the code folder's entries to
# whatever it inherits, so start from the original on every (re)apply.
_image_pythonpath="${PYTHONPATH:-}"
_apply_paths() {
    local code exports
    code="$(env -u SRCDIR canfar-lab config workspace path --ensure 2>>"${_dsh_state}/logs/paths.log")" || code=""
    [[ -n "${code}" ]] || code="${SCRATCH:-/scratch}/src"
    if ! mkdir -p "${code}" 2>/dev/null; then
        astroai_boot_log "WARN: code folder ${code} is not writable; using ${_root}/src"
        code="${_root}/src"
        mkdir -p "${code}"
    fi
    exports="$(env "${_path_vars[@]/#/-u}" PYTHONPATH="${_image_pythonpath}" SRCDIR="${code}" \
        canfar-lab env export --no-ensure 2>>"${_dsh_state}/logs/paths.log")" || exports=""
    if [[ -n "${exports}" ]]; then
        unset "${_path_vars[@]}"
        eval "${exports}"
    else  # keep the inherited cache paths rather than falling back to ~/.cache on /arc
        astroai_boot_log "WARN: canfar-lab env export failed; see ${_dsh_state}/logs/paths.log"
    fi
    export SRCDIR="${code}" WORK="${code}" TMPDIR="${_dsh_state}/tmp"
    # Tells Settings which folder the running tools use (to offer a restart).
    printf '%s\n' "${code}" >"${_dsh_state}/live-code-dir"
    mkdir -p "${SRCDIR}"
}
export CANFAR_LAB_LIVE_CODE_FILE="${_dsh_state}/live-code-dir"
# Settings writes this file to restart the tools in a new code/cache folder.
export CANFAR_LAB_RESTART_FILE="${_dsh_state}/restart-tools"
rm -f "${CANFAR_LAB_RESTART_FILE}"
_apply_paths
mkdir -p "${HOME}/.dsh"
astroai_boot_log "studio: code folder ${SRCDIR}"

# dsh profile `astroai`: MCP, presets and the vendored AstroAI plugins. No pnpm fetch.
canfar-lab --yes studio --prepare --profile canfar --no-install --no-team \
    >>"${_dsh_state}/logs/studio-prepare.log" 2>&1 \
    || astroai_boot_log "WARN: studio --prepare failed, see ${_dsh_state}/logs/studio-prepare.log"

# Opt-in local Chat model (`canfar lab model use local`): copy the staged weights
# to scratch and start llama-server on loopback. A no-op unless the user chose it.
canfar-lab model ensure >>"${_dsh_state}/logs/local-model.log" 2>&1 &

_trust=()
# shellcheck disable=SC2086  # split the comma list into words
for _h in ws-uv.canfar.net ws-uvic.canfar.net staging.canfar.net workloads.canfar.net \
    workload-uv.canfar.net ${ASTROAI_STUDIO_TRUSTED_HOST//,/ } "$(hostname -f 2>/dev/null || hostname)"; do
    [[ -n "${_h}" ]] && _trust+=(--trusted-host "${_h}")
done

# Stop a process (its whole group when it leads one); KILL after $2 seconds.
_stop_pid() {
    local pid="$1" grace="${2:-10}" i
    [[ -n "${pid}" ]] || return 0
    kill -- "-${pid}" 2>/dev/null || kill "${pid}" 2>/dev/null || return 0
    for (( i = 0; i < grace * 5; i++ )); do
        kill -0 "${pid}" 2>/dev/null || { wait "${pid}" 2>/dev/null || true; return 0; }
        sleep 0.2
    done
    kill -9 -- "-${pid}" 2>/dev/null || kill -9 "${pid}" 2>/dev/null || true
    wait "${pid}" 2>/dev/null || true
}

_start_dsh() {
    # The old dsh must be gone first: it holds :${DSH_PORT}, and its token line
    # in the log would otherwise be captured as the new one.
    _stop_pid "${DSH_PID:-}" 10
    : >"${_dsh_log}"
    rm -f "${ASTROAI_DSH_TOKEN_FILE}"
    # dsh reads keys from ~/.dsh/.credentials.yaml first and the environment only
    # for a key the file lacks: a copy inherited from ~/.canfar/lab/.env would
    # keep a key cleared in Settings alive (the dsh routes in canfar-lab's support.yaml).
    # DSH_TELEMETRY_DISABLED: no session-log export to DeepSeek on thumbs up/down.
    # Own process group, so a stop also reaches the agents and MCP servers it runs.
    (cd "${SRCDIR}" && exec setsid env -u OPENCODE_API_KEY -u DEEPSEEK_API_KEY \
        -u GEMINI_API_KEY -u OPENAI_API_KEY -u ANTHROPIC_API_KEY DSH_TELEMETRY_DISABLED=1 \
        dsh --profile astroai --no-open --port "${DSH_PORT}" "${_trust[@]}") \
        >>"${_dsh_log}" 2>&1 &
    DSH_PID=$!
    _token_logged=""
    _DSH_STARTED=${SECONDS}
    astroai_boot_log "studio: dsh pid=${DSH_PID} on :${DSH_PORT}"
}

# Settings tab. On the first start, --restore reinstalls last session's agents
# and --restore-code brings the latest snapshot back into an empty scratch code
# folder (per the user's "restore at start" setting); a restart after a crash
# does neither. It also takes automatic snapshots and a last one on SIGTERM;
# cleanup() waits for it.
_LAB_RESTORE=(--restore --restore-code) _LAB_STARTED=0 _LAB_FAILS=0
_start_lab() {
    (cd "${SRCDIR}" && CANFAR_LAB_WEB_TOKEN="${_lab_token}" exec canfar-lab web --port "${CANFAR_LAB_WEB_PORT}" \
        --token-file "${_dsh_state}/lab-web.token" "${_LAB_RESTORE[@]}") >>"${_lab_log}" 2>&1 &
    LAB_PID=$!
    _LAB_RESTORE=()
    _LAB_STARTED=${SECONDS}
    astroai_boot_log "studio: canfar lab web pid=${LAB_PID} on :${CANFAR_LAB_WEB_PORT}"
}

# On-demand tools. Each serves on loopback; the proxy routes its tab.
_base="${skaha_sessionid:+/session/contrib/${skaha_sessionid}}"
# Markers the proxy reads: <tab>.started (it ran once), <tab>.failed (gave up; holds the log path).
_tool_state="${_dsh_state}/tool-state"
mkdir -p "${_tool_state}"
_DSH_STARTED=0 _DSH_FAILS=0
_start_tool() {
    local name="$1" log="${_dsh_state}/logs/$1.log"
    case "${name}" in
        terminal)
            (cd "${SRCDIR}" && HOST=127.0.0.1 PORT="${ASTROAI_TERMINAL_PORT}" PWD="${SRCDIR}" \
                ASTROAI_TAB_TITLE="${ASTROAI_TAB_TITLE}" exec setsid node /opt/ghostty-web/server.mjs) >>"${log}" 2>&1 &
            ;;
        jupyter)
            # Image config comes from /etc/jupyter (system path); the user's own
            # ~/.jupyter settings and workspaces carry over between sessions.
            # No token here, so Jupyter's own same-origin checks stay on: the
            # image config allows any Origin and skips XSRF, which would let
            # another site open kernels with the user's cookie.
            # The proxy forwards the browser's Host, so same-origin passes.
            mkdir -p "${_dsh_state}/jupyter-runtime"
            (cd "${SRCDIR}" && JUPYTER_RUNTIME_DIR="${_dsh_state}/jupyter-runtime" \
                exec setsid jupyter lab --ip 127.0.0.1 \
                --port "${ASTROAI_JUPYTER_PORT}" --no-browser --ServerApp.token='' \
                --ServerApp.password='' --ServerApp.allow_remote_access=True \
                --ServerApp.allow_origin='' --ServerApp.disable_check_xsrf=False \
                --ServerApp.base_url="${_base}/jupyter/" --ServerApp.root_dir=/ \
                --ServerApp.preferred_dir="${SRCDIR}" --ServerApp.log_level=WARN) >>"${log}" 2>&1 &
            ;;
        marimo)
            # Notebooks in the code folder; marimo serves under its own base path.
            (cd "${SRCDIR}" && exec setsid marimo --log-level warn edit --headless --no-token \
                --skip-update-check --host 127.0.0.1 --port "${ASTROAI_MARIMO_PORT}" \
                --base-url "${_base}/marimo" "${SRCDIR}") >>"${log}" 2>&1 &
            ;;
        vscode)
            # Settings and extensions in ~/.openvscode-server (shared with the
            # VS Code image); the image's machine defaults are refreshed each start.
            local vsdata="${HOME}/.openvscode-server"
            mkdir -p "${vsdata}/data/Machine"
            cp -f /opt/openvscode-server/data/Machine/settings.json \
                "${vsdata}/data/Machine/settings.json" 2>/dev/null || true
            # The openvscode-server wrapper does not exec node: own group, so a stop reaches it.
            setsid openvscode-server --host 127.0.0.1 --port "${ASTROAI_VSCODE_PORT}" \
                --without-connection-token --server-base-path "${_base}/vscode" \
                --server-data-dir "${vsdata}" \
                --default-folder "${SRCDIR}" >>"${log}" 2>&1 &
            ;;
        *) return 1 ;;
    esac
    TOOL_PID[${name}]=$!
    TOOL_STARTED[${name}]=${SECONDS}
    : >"${_tool_state}/${name}.started"
    rm -f "${_tool_state}/${name}.failed"
    astroai_boot_log "studio: ${name} pid=${TOOL_PID[${name}]}"
}

_supervise_tools() {
    local req name pid
    for req in "${_dsh_state}"/tools/*; do
        [[ -e "${req}" ]] || continue
        name="${req##*/}"
        pid="${TOOL_PID[${name}]:-}"
        if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
            # Up for a minute: earlier crashes no longer count toward giving up.
            (( SECONDS - ${TOOL_STARTED[${name}]:-0} > 60 )) && TOOL_FAILS[${name}]=0
            continue
        fi
        if [[ -n "${pid}" ]] && (( SECONDS - ${TOOL_STARTED[${name}]:-0} < 15 )); then
            TOOL_FAILS[${name}]=$(( ${TOOL_FAILS[${name}]:-0} + 1 ))
        fi
        if (( ${TOOL_FAILS[${name}]:-0} >= 3 )); then
            # Crashing on start: stop retrying until the tab is opened again.
            astroai_boot_log "studio: ${name} keeps exiting, see ${_dsh_state}/logs/${name}.log"
            # The tab shows "could not start" with the log, not an endless "starting".
            printf '%s\n' "${_dsh_state}/logs/${name}.log" >"${_tool_state}/${name}.failed"
            rm -f "${req}"
            unset "TOOL_PID[${name}]"
            TOOL_FAILS[${name}]=0
            continue
        fi
        _start_tool "${name}" || rm -f "${req}"
    done
}

_restart_tools() {
    rm -f "${CANFAR_LAB_RESTART_FILE}"
    _apply_paths
    astroai_boot_log "studio: restarting tools in ${SRCDIR}"
    local name
    for name in "${!TOOL_PID[@]}"; do
        _stop_pid "${TOOL_PID[${name}]}" 8
        unset "TOOL_PID[${name}]"
        TOOL_FAILS[${name}]=0
    done
    # Terminal shells live in a persistent tmux server: end it so new shells open
    # in the new folder with the new environment.
    tmux kill-server 2>/dev/null || true
    _start_dsh  # kills the old dsh first; chats live in its state dir, not the cwd
}

_capture_dsh_token() {
    local tok
    tok="$(grep -aoE '[?&]token=[A-Za-z0-9_-]+' "${_dsh_log}" 2>/dev/null | tail -1 | cut -d= -f2-)"
    [[ -n "${tok}" ]] || return 1
    printf '%s\n' "${tok}" >"${ASTROAI_DSH_TOKEN_FILE}"
}

_start_dsh
_start_lab
astroai_boot_log "studio: services started, supervising"

# A supervisor must not exit on one failed command.
set +e
while true; do
    kill -0 "${PROXY_PID}" 2>/dev/null || { astroai_boot_log "studio: proxy died, restarting"; _start_proxy; }
    if ! kill -0 "${DSH_PID}" 2>/dev/null; then
        (( SECONDS - _DSH_STARTED < 20 )) && _DSH_FAILS=$(( _DSH_FAILS + 1 ))
        if (( _DSH_FAILS >= 3 )) && [[ ! -e "${_tool_state}/agent.failed" ]]; then
            astroai_boot_log "studio: dsh keeps exiting, see ${_dsh_log}; retrying every 30s"
            cp -f "${_dsh_log}" "${_dsh_state}/logs/dsh-failed.log" 2>/dev/null || true
            printf '%s\n' "${_dsh_state}/logs/dsh-failed.log" >"${_tool_state}/agent.failed"
        fi
        # Back off once it is failing; the Chat tab's "Try again" clears the marker.
        if [[ ! -e "${_tool_state}/agent.failed" ]] || (( SECONDS - _DSH_STARTED >= 30 )); then
            astroai_boot_log "studio: dsh died, restarting (tail ${_dsh_log})"
            tail -n 20 "${_dsh_log}" | sed 's/^/  dsh: /' >&2 || true
            _start_dsh
        fi
    fi
    if ! kill -0 "${LAB_PID}" 2>/dev/null; then
        (( SECONDS - _LAB_STARTED < 20 )) && _LAB_FAILS=$(( _LAB_FAILS + 1 ))
        # Crashing on start: retry every 30 s instead of every 2 s.
        if (( _LAB_FAILS < 3 || SECONDS - _LAB_STARTED >= 30 )); then
            astroai_boot_log "studio: Settings (canfar lab web) died, restarting; see ${_lab_log}"
            _start_lab
        fi
    elif (( SECONDS - _LAB_STARTED > 60 )); then
        _LAB_FAILS=0
    fi
    [[ -e "${CANFAR_LAB_RESTART_FILE}" ]] && _restart_tools
    _supervise_tools
    if [[ -z "${_token_logged}" ]] && _capture_dsh_token; then
        astroai_boot_log "dsh web token captured for Skaha Connect redirect"
        _token_logged=1
        _DSH_FAILS=0
        rm -f "${_tool_state}/agent.failed"
        : >"${_tool_state}/agent.started"
    fi
    sleep 2 & wait $!  # a foreground sleep would delay the TERM trap
done
