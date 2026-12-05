# shellcheck shell=bash
# AstroAI improc PATH — one science venv.
# sourcextractor++ and SkyMaker are on /usr/local/bin. Do not prepend another
# interpreter; ngmix, GalSim, torch, and TensorFlow all use this venv.
# Bash-only (/etc/profile sources profile.d for all login shells, including sh).
if [ -z "${BASH_VERSION:-}" ]; then
    return 0 2>/dev/null || exit 0
fi

# Put the improc venv ahead of the platform venv (/opt/canfar/bin) that astroai.sh
# prepends, so `python3` is the science venv in shells and in the processes a
# Studio session starts. Never ahead of a venv or pixi env activated later.
_improc_prepend() {
    local p="$1" rest
    [[ -n "${p}" && -d "${p}" ]] || return 0
    case ":${PATH}:" in
        *":${p}:"*"/opt/canfar/bin:/opt/astroai/bin:"*) return 0 ;;
        *":/opt/canfar/bin:/opt/astroai/bin:"*) ;;
        *":${p}:"*) return 0 ;;
    esac
    rest=":${PATH}:"
    while [[ "${rest}" == *":${p}:"* ]]; do rest="${rest//:${p}:/:}"; done
    rest="${rest#:}"
    rest="${rest%:}"
    export PATH="${p}${rest:+:${rest}}"
}

_improc_prepend /opt/astroai/venv/improc/bin
unset -f _improc_prepend
