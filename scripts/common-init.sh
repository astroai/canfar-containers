#!/bin/bash -e
# Shared session setup: code on WORK, data on SCRATCH, config on /arc.

if [[ -f /opt/astroai/lib/astroai-env-common.sh ]]; then
    # shellcheck disable=SC1091
    source /opt/astroai/lib/astroai-env-common.sh
elif [[ -f "${BASH_SOURCE[0]%/*}/lib/astroai-env-common.sh" ]]; then
    # Repo checkout (host tests: scripts/lib/test_session_shell.sh).
    # shellcheck disable=SC1091
    source "${BASH_SOURCE[0]%/*}/lib/astroai-env-common.sh"
fi
if ! declare -F astroai_boot_log >/dev/null 2>&1; then
    # Last resort when env-common is missing from the image.
    astroai_boot_log() { echo "[astroai-boot] $*" >&2 || true; }
fi

# With bash -e, surface the failing command in canfar logs / boot.log.
trap 'astroai_boot_log "common-init:ERR line=${LINENO} rc=$? cmd=${BASH_COMMAND}"' ERR

astroai_boot_log "common-init:start"
declare -F astroai_ensure_user >/dev/null 2>&1 && astroai_ensure_user

if [[ -f /etc/profile.d/astroai.sh ]]; then
    # shellcheck disable=SC1091
    source /etc/profile.d/astroai.sh
fi
if [[ -f /etc/profile.d/improc.sh ]]; then
    # shellcheck disable=SC1091
    source /etc/profile.d/improc.sh
fi
if [[ -f /etc/profile.d/specproc.sh ]]; then
    # shellcheck disable=SC1091
    source /etc/profile.d/specproc.sh
fi
astroai_boot_log "common-init:profile.d done"
# Clusters a session starts use ray-manager/ray-worker at the image's own tag;
# a dev build ("local") has no such tag on Harbor, so use canfar-lab's default.
[[ "${RAY_IMAGE_TAG:-}" == "local" ]] && unset RAY_IMAGE_TAG

_cache_dirs=(
    "${CANFAR_LAB_BIN_DIR:-${SCRATCH:+${SCRATCH}/.local/bin}}"
    "${CANFAR_LAB_SAVE_DIR:-${HOME}/.canfar/lab/saves}"
    "${CANFAR_LAB_CONFIG_DIR:-${HOME}/.canfar/lab}"
    "${HOME}/.ssh"
    "${XDG_CONFIG_HOME:-${HOME}/.config}"
    ${XDG_CACHE_HOME:+"${XDG_CACHE_HOME}"}
    ${UV_CACHE_DIR:+"${UV_CACHE_DIR}"}
    ${PIP_CACHE_DIR:+"${PIP_CACHE_DIR}"}
    "${PIXI_HOME:-${HOME}/.pixi}"
    ${PIXI_CACHE_DIR:+"${PIXI_CACHE_DIR}"}
    ${RATTLER_CACHE_DIR:+"${RATTLER_CACHE_DIR}"}
    "${MAMBA_ROOT_PREFIX:-${HOME}/.local/share/micromamba}"
    ${MAMBA_PKGS_DIRS:+"${MAMBA_PKGS_DIRS}"}
    ${NPM_CONFIG_CACHE:+"${NPM_CONFIG_CACHE}"}
    ${HF_HOME:+"${HF_HOME}"}
    ${TORCH_HOME:+"${TORCH_HOME}"}
    ${MPLCONFIGDIR:+"${MPLCONFIGDIR}"}
)

for d in "${_cache_dirs[@]}"; do
    [[ -n "${d}" ]] || continue
    # A full /arc quota or a read-only mount must not end the session (bash -e).
    mkdir -p "${d}" 2>/dev/null || astroai_boot_log "common-init:WARN cannot create ${d}"
done
chmod 700 "${HOME}/.ssh" 2>/dev/null || true
astroai_boot_log "common-init:dirs ready"

# TMPDIR must exist: mktemp, pip, Jupyter and IRAF (tmp$) fail on a missing one.
# Checked again after `canfar-lab env export`, which may point it elsewhere.
_astroai_ensure_tmpdir() {
    [[ -n "${TMPDIR:-}" ]] || return 0
    if ! { mkdir -p "${TMPDIR}" 2>/dev/null && [[ -w "${TMPDIR}" ]]; }; then
        astroai_boot_log "common-init:WARN TMPDIR=${TMPDIR} not writable; using /tmp"
        export TMPDIR=/tmp
    fi
}
_astroai_ensure_tmpdir

command -v astroai_quota_startup_check &>/dev/null && astroai_quota_startup_check
astroai_boot_log "common-init:quota done"

if astroai_scratch_available; then
    git config --global --add safe.directory "$(astroai_scratch_dir)" 2>/dev/null || true
fi
_src_root="$(astroai_src_dir)"
git config --global --add safe.directory "${_src_root}" 2>/dev/null || true
mkdir -p "${_src_root}" 2>/dev/null || true
cd "${_src_root}" 2>/dev/null || cd "${HOME}" 2>/dev/null || cd /tmp
astroai_boot_log "common-init:work=${PWD}"

# Track session start time for canfar-lab status; reset per-session auto-archive markers
# Best effort: a full /arc quota or read-only home must not end the session (bash -e).
_state="${CANFAR_LAB_CONFIG_DIR:-${HOME}/.canfar/lab}"
mkdir -p "${_state}" 2>/dev/null || true
{ date -u +%s > "${_state}/session-started"; } 2>/dev/null \
    || astroai_boot_log "common-init:WARN cannot write ${_state}/session-started"
rm -f "${_state}/auto-archived" "${_state}"/auto-archived-* 2>/dev/null || true

if [[ ! -f "${_state}/welcomed" ]]; then
    touch "${_state}/welcomed" 2>/dev/null || true
    if [[ -t 1 ]]; then
        cat <<'WELCOME'

  Welcome to AstroAI on CANFAR!
  ─────────────────────────────
  canfar lab init <name>     New project       canfar lab cluster start
  canfar lab clone <repo>    Clone from GitHub  canfar lab run train.py --cpus 2
  canfar lab --help          Command list       less /opt/astroai/USAGE.md

  Storage: $SRCDIR (code)  $SCRATCH (data/caches)  /arc (shared across sessions)
  Persist: canfar lab save / git push  (session disks die with the session; $SRCDIR survives container OOM)
  Agents:  canfar lab agent setup              # configs + MCP/rules (first time)
           npx skills add astroai/canfar-skills   # skill packs (skills.sh)
           canfar lab agent install codex      # public release — no GitHub login
WELCOME
        if [[ "${ASTROAI_SESSION_KIND:-}" == "terminal" ]]; then
            printf '\n\033[1;36m%s\033[0m\n' "  Tmux: Ctrl-b c (new tab)  Ctrl-b n/p (switch)  Ctrl-b z (zoom)"
        fi
    fi
fi

# Startup scripts exec(3) into ghostty-web/jupyter/etc. Drop the profile guard so login
# children (bash -l in terminal tmux) re-source profile after /etc/profile.

# Notebook-safe caches even when platform overrides Jupyter CMD.
if command -v canfar-lab >/dev/null 2>&1; then
  astroai_boot_log "common-init:env export"
  eval "$(canfar-lab env export 2>/dev/null)" || true
  _astroai_ensure_tmpdir
  astroai_boot_log "common-init:env export done"
  if [[ "${ASTROAI_SESSION_KIND:-}" == "notebook" || "${ASTROAI_LAB_ENSURE_KERNEL:-}" == "1" ]]; then
    # Scratch-safe default kernel — notebook sessions only (slow pip install).
    canfar-lab kernel ensure --name astroai >/dev/null 2>&1 || true
  fi
  # Agent configs (MCP, rules, tools). Skills via npx skills — not AstroAI.
  # UI sessions default to background setup;
  # terminal stays opt-in so terminal users are not surprised.
  #   ASTROAI_LAB_AGENT_SETUP=0     skip (explicit)
  #   ASTROAI_LAB_AGENT_SETUP=1     run in foreground before UI
  #   ASTROAI_LAB_AGENT_SETUP=bg    run in background
  _agent_setup="${ASTROAI_LAB_AGENT_SETUP:-}"
  if [[ -z "${_agent_setup}" ]]; then
    case "${ASTROAI_SESSION_KIND:-}" in
      # marimo runs its own `agent setup marimo` in startup — avoid lock race.
      # studio: its Settings tab restores agents itself (canfar lab web --restore).
      openresearch|vscode) _agent_setup="bg" ;;
      *) _agent_setup=0 ;;
    esac
  fi
  _agent_state="${HOME}/.canfar/lab"
  _agent_log="${_agent_state}/agent-setup.log"
  # Scratch is per-session. Restore durable ~/.dsh before Studio/dsh boot, but
  # do not block Connect on multi-hundred-MB force-relocates (those run async).
  if command -v canfar-lab >/dev/null 2>&1; then
    mkdir -p "${_agent_state}" 2>/dev/null || true
    {
      echo "---- $(date -u +%Y-%m-%dT%H:%M:%SZ) agent layout --boot ----"
      canfar-lab --yes agent layout --boot
    } >>"${_agent_state}/agent-runtime.log" 2>&1 || true
    (
      echo "---- $(date -u +%Y-%m-%dT%H:%M:%SZ) agent layout (full, bg) ----"
      canfar-lab --yes agent layout
      echo "---- $(date -u +%Y-%m-%dT%H:%M:%SZ) agent layout end ----"
    ) >>"${_agent_state}/agent-runtime.log" 2>&1 &
  fi
  _agent_needs_run=0
  if [[ ! -f "${_agent_state}/agent-setup-stamp" || -f "${_agent_state}/agent-setup-failed" ]]; then
    _agent_needs_run=1
  fi
  _run_agent_setup() {
    mkdir -p "${_agent_state}"
    touch "${_agent_state}/agent-setup-pending"
    local _rc=0
    {
      echo "---- $(date -u +%Y-%m-%dT%H:%M:%SZ) agent setup start kind=${ASTROAI_SESSION_KIND:-} ----"
      canfar-lab --yes agent setup
      _rc=$?
      echo "---- $(date -u +%Y-%m-%dT%H:%M:%SZ) agent setup end exit=${_rc} ----"
    } >>"${_agent_log}" 2>&1 || _rc=1  # the log could not be opened
    rm -f "${_agent_state}/agent-setup-pending"
    # One line in canfar logs even though detail stays in agent-setup.log.
    if [[ "${_rc}" -ne 0 ]]; then
      astroai_boot_log "agent setup failed rc=${_rc} — see ${_agent_log}"
      return "${_rc}"
    fi
    return 0
  }
  case "${_agent_setup}" in
    1|true|yes)
      if [[ "${_agent_needs_run}" == "1" ]]; then
        astroai_boot_log "common-init:agent setup fg → ${_agent_log}"
        _run_agent_setup || true
      fi
      ;;
    bg|background)
      if [[ "${_agent_needs_run}" == "1" ]]; then
        (_run_agent_setup || true) &
        astroai_boot_log "common-init:agent setup bg pid=$! → ${_agent_log}"
      fi
      ;;
  esac
fi

unset CANFAR_LAB_PROFILE_LOADED
unset -f _astroai_ensure_tmpdir
trap - ERR
astroai_boot_log "common-init:done"
