#!/bin/bash
# IRAF CL launcher for AstroAI sessions — installed as cl, ecl, irafcl and vocl
# in /usr/local/bin, ahead of Debian's /usr/bin/irafcl.
#
# Debian's irafcl maps IRAF's tmp$ to $TMPDIR. On CANFAR, TMPDIR is a per-user
# scratch path that may not exist yet (headless jobs, a new cache root), and the
# CL then dies at login.cl: "cannot open `tmp$pipeNNN' for writing". Make sure
# tmp$ is a writable directory, give the CL a terminal type, then start the
# flavour this was called as (irafcl picks cl.e / ecl.e / vocl.e from its name).
set -u

name="${0##*/}"
case "${name}" in
    cl | ecl | vocl | irafcl) ;;
    *) name=irafcl ;;
esac

# An explicit $tmp (IRAF's own variable) wins over TMPDIR, as in irafcl.
_dir="${tmp:-${TMPDIR:-/tmp}}"
_dir="${_dir%/}"
if ! { mkdir -p "${_dir}" 2>/dev/null && [[ -w "${_dir}" ]]; }; then
    _dir=/tmp
fi
export TMPDIR="${_dir}"
export tmp="${_dir}/"
# IRAF's forked subprocesses close every descriptor up to the open-files limit
# before they exec. Container runtimes can set that limit to ~2^30-2^31
# (BuildKit, containerd LimitNOFILE=infinity), and the CL then spins for
# minutes at startup. Cap the soft limit; the hard limit is left alone.
_nofile="$(ulimit -Sn 2>/dev/null || echo 1024)"
if [[ "${_nofile}" == unlimited || "${_nofile}" -gt 65536 ]]; then
    ulimit -Sn 65536 2>/dev/null || ulimit -Sn 4096 2>/dev/null || true
fi
unset _nofile

# login.cl calls envget("TERM") and envget("USER"): either one missing is a
# fatal CL startup error (headless jobs and plain `docker run` may lack both).
export TERM="${TERM:-xterm}"
# `id -un` prints the bare uid AND fails when the uid has no passwd entry.
if [[ -z "${USER:-}" ]]; then
    USER="$(id -un 2>/dev/null)" || USER=""
    [[ "${USER}" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]] || USER=user
fi
export USER

exec "/usr/lib/iraf/shim/${name}" "$@"
