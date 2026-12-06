# syntax=docker/dockerfile:1
# AstroAI Python foundation: Debian slim + uv + pixi + micromamba (system-wide paths).
# Pinned: an unpinned install layer is cached and never re-runs, so "latest at
# build" really meant "latest when this machine first built it". Bump the ARGs.

ARG PYTHON_VERSION=3.13
# Single shared interpreter for base, ray-*, improc, specproc (and studios).
# Stay on 3.13 until CADC/clint is clean on 3.14. Ray ships cp313 wheels.
# Never let uv download a second Python into the image: that would fork ABIs
# and bloat every child.

FROM python:${PYTHON_VERSION}-slim

# Re-declare after FROM so ENV can see the bake/Make value.
ARG PYTHON_VERSION=3.13
ARG UV_VERSION=0.13.13
ARG PIXI_VERSION=0.86.0
# micromamba-releases tag (<version>-<build>); checked against its .sha256.
ARG MICROMAMBA_VERSION=2.10.0-0

LABEL org.opencontainers.image.title="AstroAI Python Runtime" \
      org.opencontainers.image.vendor="AstroAI"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update && apt-get install -y --no-install-recommends \
    bzip2 \
    ca-certificates \
    curl \
    && rm -rf /var/lib/apt/lists/*

# Bake/Make PYTHON_VERSION is the only supported minor. Child images assert
# science/Ray venvs match this (see scripts/lib/assert-image-python.sh).
ENV ASTROAI_PYTHON_VERSION=${PYTHON_VERSION} \
    UV_PYTHON=${PYTHON_VERSION} \
    UV_PYTHON_DOWNLOADS=never \
    UV_NO_MANAGED_PYTHON=1 \
    UV_TOOL_DIR=/usr/local/share/uv/tools \
    UV_TOOL_BIN_DIR=/usr/local/bin \
    PIXI_HOME=/usr/local/share/pixi \
    PIXI_BIN_DIR=/usr/local/bin \
    PIXI_CACHE_DIR=/usr/local/share/pixi/cache
# ^ UV_PYTHON_DOWNLOADS=never keeps one system CPython (the official image).
# Session users: /etc/astroai-lab/profile.sh via canfar-lab env export overrides
# runtime and cache dirs to scratch when /scratch is mounted.

ENV MAMBA_ROOT_PREFIX=/usr/local/share/micromamba \
    MAMBA_PKGS_DIRS=/usr/local/share/micromamba/pkgs
# ^ build-time paths only. Session users: canfar-lab env export sets MAMBA_ROOT_PREFIX
# and MAMBA_PKGS_DIRS under scratch when /scratch is mounted.

# PIXI_NO_PATH_UPDATE: the pixi installer would add a PATH line to /root/.bashrc.
RUN curl -fLsS "https://astral.sh/uv/${UV_VERSION}/install.sh" \
    | env UV_UNMANAGED_INSTALL=/usr/local/bin sh \
    && curl -fsSL https://pixi.sh/install.sh \
    | env PIXI_VERSION="${PIXI_VERSION}" PIXI_NO_PATH_UPDATE=1 \
        PIXI_HOME=/usr/local/share/pixi PIXI_BIN_DIR=/usr/local/bin bash \
    && ARCH="$(uname -m)" \
    && case "${ARCH}" in \
        x86_64) MAMBA_ARCH=linux-64 ;; \
        aarch64) MAMBA_ARCH=linux-aarch64 ;; \
        *) echo "unsupported arch: ${ARCH}" >&2; exit 1 ;; \
       esac \
    # micromamba from its GitHub release (micro.mamba.pm is flaky: HTTP 500s),
    # checked against the .sha256 published with the same release.
    && mm_url="https://github.com/mamba-org/micromamba-releases/releases/download/${MICROMAMBA_VERSION}/micromamba-${MAMBA_ARCH}" \
    && curl -fsSL --retry 3 -o /usr/local/bin/micromamba "${mm_url}" \
    && echo "$(curl -fsSL --retry 3 "${mm_url}.sha256" | cut -d' ' -f1)  /usr/local/bin/micromamba" | sha256sum -c - \
    && chmod 755 /usr/local/bin/micromamba \
    && ln -sf micromamba /usr/local/bin/mamba \
    && uv --version | grep -F " ${UV_VERSION}" \
    && pixi --version | grep -F " ${PIXI_VERSION}" \
    && micromamba --version | grep -Fx "${MICROMAMBA_VERSION%-*}" \
    && ! grep -qsF /usr/local/bin /root/.bashrc \
    && command -v uvx >/dev/null \
    && python3 -c "import os, sys; w=os.environ['ASTROAI_PYTHON_VERSION']; assert f'{sys.version_info[0]}.{sys.version_info[1]}'==w, (sys.version, w)"
