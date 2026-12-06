# shellcheck shell=bash
# AstroAI specproc PATH and spectrum-stack variables.
# Bash-only (/etc/profile sources profile.d for login shells, including sh).
if [ -z "${BASH_VERSION:-}" ]; then
    return 0 2>/dev/null || exit 0
fi

# Put the specproc venv and Julia ahead of the platform venv (/opt/canfar/bin) that astroai.sh
# prepends, so `python3` is the science venv in shells and in the processes a
# Studio session starts. Never ahead of a venv or pixi env activated later.
_specproc_prepend() {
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

_specproc_prepend /opt/astroai/venv/specproc/bin
_specproc_prepend /opt/astroai/julia/bin
unset -f _specproc_prepend

export SPS_HOME="${SPS_HOME:-/opt/astroai/fsps}"
export JULIA_PROJECT="${JULIA_PROJECT:-/opt/astroai/julia/korg}"
export TURBOSPECTRUM_ROOT="${TURBOSPECTRUM_ROOT:-/opt/astroai/Turbospectrum_NLTE}"
export TSFITPY_ROOT="${TSFITPY_ROOT:-/opt/astroai/TSFitPy}"
export SPECPROC_DATA="${SPECPROC_DATA:-/specproc-data}"
export ARIADNE_MODELS="${ARIADNE_MODELS:-${SPECPROC_DATA}/models/ariadne/spectra}"
export ISOCHRONES="${ISOCHRONES:-${SPECPROC_DATA}/isochrones}"
export DUSTMAPS_CONFIG_FNAME="${DUSTMAPS_CONFIG_FNAME:-/opt/astroai/share/specproc/dustmapsrc}"

# Caches go on scratch when that disk is there and writable (SCRATCH is always
# set by the image, even when /scratch is not mounted), otherwise under TMPDIR.
_specproc_cache="${SCRATCH:-/tmp}"
[[ -d "${_specproc_cache}" && -w "${_specproc_cache}" ]] || _specproc_cache="${TMPDIR:-/tmp}"

# Korg's precompile cache is not in the image: the first depot entry must be
# writable. The image depot stays on the path so the installed package and its
# artifact links are still found.
_julia_write="${_specproc_cache}/julia-compile"
mkdir -p "${_julia_write}" 2>/dev/null || true
export JULIA_DEPOT_PATH="${_julia_write}:/opt/astroai/julia/depot"
unset _julia_write

# Payne Zero compiles numba kernels and builds synthesis caches on first use.
# The checkout under /opt is read-only, so both caches go on scratch (per
# session). Point them at a /arc/projects folder to keep them across sessions.
export PAYNE_ZERO_NUMBA_CACHE_DIR="${PAYNE_ZERO_NUMBA_CACHE_DIR:-${_specproc_cache}/payne-zero/numba-atmosphere}"
export PAYNE_ZERO_SYNTHESIS_CACHE_DIR="${PAYNE_ZERO_SYNTHESIS_CACHE_DIR:-${_specproc_cache}/payne-zero/synthesis}"
unset _specproc_cache

# pykurucz is a repo checkout, not an installed distribution.
case ":${PYTHONPATH:-}:" in
    *":/opt/astroai/pykurucz:"*) ;;
    *) export PYTHONPATH="/opt/astroai/pykurucz${PYTHONPATH:+:${PYTHONPATH}}" ;;
esac

# pymoog reads $HOME/.pymoog. The image keeps that tree under /opt so it
# does not land in the home quota. Skip when the user already has one.
if [[ -d /opt/astroai/pymoog-home/.pymoog && -n "${HOME:-}" && ! -e "${HOME}/.pymoog" ]]; then
    ln -s /opt/astroai/pymoog-home/.pymoog "${HOME}/.pymoog" 2>/dev/null || true
fi
