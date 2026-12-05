# syntax=docker/dockerfile:1
# AstroAI base: platform CLI + monitoring + compression. No browser UI.
#
# Apt packages: root-only tools not practical via pixi/uv/micromamba.
# GCC + Rust + autotools, common astronomy headers; heavy ML stacks stay in pixi.

ARG PYTHON_VERSION=3.13

# Optional unreleased canfar-lab wheel(s) for /opt/canfar (bake context
# canfar-lab-dist; make passes CANFAR_LAB_DIST). Empty: PyPI.
FROM scratch AS canfar-lab-dist

FROM astroai-python:${PYTHON_VERSION}

LABEL org.opencontainers.image.title="AstroAI Base" \
      org.opencontainers.image.description="Headless dev environment for CANFAR" \
      io.canfar.skaha.session.type="headless"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Keep apt layers lean: never install docs/man/info (dpkg excludes them).
RUN printf '%s\n' \
      'path-exclude=/usr/share/doc/*' \
      'path-include=/usr/share/doc/*/copyright' \
      'path-exclude=/usr/share/man/*' \
      'path-exclude=/usr/share/info/*' \
      'path-exclude=/usr/share/lintian/*' \
      > /etc/dpkg/dpkg.cfg.d/01-nodoc \
    && apt-get update && apt-get install -y --no-install-recommends \
    7zip \
    acl \
    aria2 \
    attr \
    autoconf \
    automake \
    bash-completion \
    bat \
    bc \
    bind9-dnsutils \
    bison \
    bsdextrautils \
    btop \
    build-essential \
    bzip2 \
    ca-certificates \
    cargo \
    cmake \
    curl \
    direnv \
    du-dust \
    emacs-nox \
    entr \
    eza \
    fd-find \
    file \
    flex \
    fzf \
    gfortran \
    gh \
    git \
    git-delta \
    git-lfs \
    gnupg \
    htop \
    hyperfine \
    iproute2 \
    iputils-ping \
    jq \
    less \
    libatomic1 \
    libcfitsio-dev \
    libfftw3-dev \
    libgsl-dev \
    libmagic1 \
    libtool \
    locales \
    lsof \
    make \
    nano \
    ncdu \
    netcat-openbsd \
    ninja-build \
    nvtop \
    openssh-client \
    parallel \
    patch \
    pigz \
    pkg-config \
    procps \
    pv \
    ripgrep \
    rsync \
    rustc \
    screen \
    shellcheck \
    sqlite3 \
    strace \
    tealdeer \
    tig \
    tmux \
    tree \
    universal-ctags \
    unzip \
    vim \
    wget \
    xxd \
    xz-utils \
    zip \
    zstd \
    && rm -rf /var/lib/apt/lists/* \
    && sed -i '/en_US.UTF-8 UTF-8/s/^# //g' /etc/locale.gen \
    && locale-gen en_US.UTF-8 \
    && git lfs install --system \
    && ln -sf /usr/bin/batcat /usr/local/bin/bat \
    && ln -sf /usr/bin/fdfind /usr/local/bin/fd \
    && git config --system core.pager delta \
    && git config --system interactive.diffFilter 'delta --color-only' \
    && git config --system delta.navigate true

# rclone from its own release: Debian's (1.60, 2022) lacks current backends.
# The ADD busts the cache when a release is published; the .deb is checked
# against the release SHA256SUMS.
ADD https://api.github.com/repos/rclone/rclone/releases/latest /tmp/rclone-release.json
RUN tag="$(jq -r .tag_name /tmp/rclone-release.json)" \
    && test -n "${tag}" && test "${tag}" != null \
    && cd /tmp \
    && curl -fsSLO --retry 5 --retry-all-errors "https://github.com/rclone/rclone/releases/download/${tag}/rclone-${tag}-linux-amd64.deb" \
    && curl -fsSL --retry 5 --retry-all-errors "https://github.com/rclone/rclone/releases/download/${tag}/SHA256SUMS" \
        | grep " rclone-${tag}-linux-amd64.deb\$" | sha256sum -c - \
    && dpkg -i "rclone-${tag}-linux-amd64.deb" \
    && rclone version | sed -n 1p \
    && rm -f /tmp/rclone-*.deb /tmp/rclone-release.json

# Node.js LTS (needs libatomic1; Node 25+ no longer bundles corepack) (official tarball + sha256 supply-chain check) so every session
# image ships node/npm/npx on PATH — the single Node version across images.
# x86_64-pinned (bake is single-arch amd64; no platform decls in docker-bake.hcl).
# Bump NODE_LTS_VERSION + NODE_LTS_SHA256 together (SHASUMS256.txt on nodejs.org).
ARG NODE_LTS_VERSION=26.14.0
ARG NODE_LTS_SHA256=9d71dc178e15eb59247e7acfc863b1ad501d0c8feffbec81ff775d43cfb0e8f1
RUN curl -fsSL -o /tmp/node.tar.xz \
      "https://nodejs.org/dist/v${NODE_LTS_VERSION}/node-v${NODE_LTS_VERSION}-linux-x64.tar.xz" \
    && echo "${NODE_LTS_SHA256}  /tmp/node.tar.xz" | sha256sum -c - \
    && tar -xJf /tmp/node.tar.xz -C /usr/local --strip-components=1 \
    && rm /tmp/node.tar.xz \
    && node --version \
    && npm --version \
    && npx --version

# Markdown TUIs — pinned GitHub releases (not in Debian apt). Bump VERSION +
# SHA256 together. x86_64-only (bake is single-arch amd64).
ARG GLOW_VERSION=3.1.0
ARG GLOW_SHA256=cd7d25a9dda31e658b543b22628838f84fb4752d531ddbef882c3ef8133096d7
ARG MDCAT_VERSION=2.7.1
ARG MDCAT_SHA256=a5610f76a8f3ca1da84326ee42f4e7b00c7daa349ad831168e71c3fbb054dae2
ARG OV_VERSION=0.55.0
ARG OV_SHA256=1f96c964fbba48b000ee4cba6ac9ba6d8ba322e0ccdcc2052501b96b4a989838
RUN curl -fsSL -o /tmp/glow.tar.gz \
      "https://github.com/charmbracelet/glow/releases/download/v${GLOW_VERSION}/glow_${GLOW_VERSION}_Linux_x86_64.tar.gz" \
    && echo "${GLOW_SHA256}  /tmp/glow.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/glow.tar.gz -C /tmp \
    && install -m 755 "/tmp/glow_${GLOW_VERSION}_Linux_x86_64/glow" /usr/local/bin/glow \
    && rm -rf /tmp/glow.tar.gz "/tmp/glow_${GLOW_VERSION}_Linux_x86_64" \
    && curl -fsSL -o /tmp/mdcat.tar.gz \
      "https://github.com/swsnr/mdcat/releases/download/mdcat-${MDCAT_VERSION}/mdcat-${MDCAT_VERSION}-x86_64-unknown-linux-gnu.tar.gz" \
    && echo "${MDCAT_SHA256}  /tmp/mdcat.tar.gz" | sha256sum -c - \
    && tar -xzf /tmp/mdcat.tar.gz -C /tmp \
    && install -m 755 "/tmp/mdcat-${MDCAT_VERSION}-x86_64-unknown-linux-gnu/mdcat" /usr/local/bin/mdcat \
    && ln -sf mdcat /usr/local/bin/mdless \
    && rm -rf /tmp/mdcat.tar.gz "/tmp/mdcat-${MDCAT_VERSION}-x86_64-unknown-linux-gnu" \
    && curl -fsSL -o /tmp/ov.zip \
      "https://github.com/noborus/ov/releases/download/v${OV_VERSION}/ov_${OV_VERSION}_linux_amd64.zip" \
    && echo "${OV_SHA256}  /tmp/ov.zip" | sha256sum -c - \
    && unzip -q /tmp/ov.zip -d /tmp \
    && install -m 755 /tmp/ov /usr/local/bin/ov \
    && rm -f /tmp/ov.zip /tmp/ov /tmp/ov.yaml /tmp/ov-less.yaml /tmp/LICENSE /tmp/README.md \
    && glow --version \
    && mdcat --version \
    && ov --version

# /opt/canfar/bin last: headless jobs (no profile) find the CADC clients and
# canfar-lab while python3 stays the system interpreter. Shells and session
# startups put /opt/canfar/bin:/opt/astroai/bin first (astroai-profile.sh).
ENV PATH="${PATH}:/opt/canfar/bin" \
    LANG=en_US.UTF-8 \
    LC_ALL=en_US.UTF-8 \
    TERM=xterm-256color \
    SHELL=/bin/bash \
    WORK=/srcdir \
    SCRATCH=/scratch

RUN printf '%s\n' \
    '[ -f /etc/profile.d/astroai.sh ] && . /etc/profile.d/astroai.sh' \
    >> /etc/bash.bashrc

COPY scripts/astroai-profile.sh /etc/profile.d/astroai.sh
RUN chmod a+r /etc/profile.d/astroai.sh

RUN mkdir -p /opt/astroai/{bin,cache,lib,venv} /cadc "${WORK}" \
    && chmod -R a+rX /opt/astroai \
    && chmod -R a+rwx /opt/astroai/cache \
    && chmod 1777 "${WORK}"  # /srcdir stays writable (clone --dir /srcdir)

COPY config/cadc-tools.txt /opt/astroai/cadc-tools.txt
COPY scripts/patch-clint-py313.sh /tmp/patch-clint-py313.sh
COPY config/canfar-lab.txt /tmp/canfar-lab.txt
COPY scripts/lib/assert-image-python.sh /opt/astroai/lib/assert-image-python.sh
# Float canfar-lab (+ CADC clients) at build time. ADD the PyPI JSON so this
# layer rebuilds when a canfar-lab release publishes (no lockfile).
ADD https://pypi.org/pypi/canfar-lab/json /tmp/canfar-lab-pypi.json
RUN chmod a+rx /opt/astroai/lib/assert-image-python.sh \
    && ln -sf /opt/astroai/lib/assert-image-python.sh /usr/local/bin/assert-image-python \
    && uv venv --python python3 /opt/canfar \
    && assert-image-python /opt/canfar/bin/python \
    && uv pip install --python /opt/canfar -r /opt/astroai/cadc-tools.txt \
    && uv pip install --python /opt/canfar -r /tmp/canfar-lab.txt \
    && /opt/canfar/bin/canfar-lab cluster --help >/dev/null \
    && printf '%s\n' \
        '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}' \
        '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
        | /opt/canfar/bin/canfar-lab mcp serve \
        | grep -q cluster_start \
    && bash /tmp/patch-clint-py313.sh /opt/canfar \
    && rm -f /tmp/patch-clint-py313.sh /tmp/canfar-lab.txt /tmp/canfar-lab-pypi.json \
    && chmod -R a+rwX /opt/canfar \
    # Copy the packaged session shell files straight out of the installed
    # canfar-lab wheel — canfar-lab itself stays an in-session tool only.
    && mkdir -p /etc/astroai-lab \
    && /opt/canfar/bin/python -c "import importlib.resources as r, shutil; p=r.files('canfar_lab.data.shell'); shutil.copy(p.joinpath('profile.sh'), '/etc/astroai-lab/profile.sh'); shutil.copy(p.joinpath('hooks.sh'), '/etc/astroai-lab/hooks.sh')" \
    && chmod a+r /etc/astroai-lab/profile.sh /etc/astroai-lab/hooks.sh \
    && test -f /etc/astroai-lab/profile.sh \
    && test -f /etc/astroai-lab/hooks.sh \
    && HOME=/tmp WORK=/srcdir SCRATCH=/scratch \
       /opt/canfar/bin/canfar-lab env export --no-ensure >/dev/null \
    && uv cache clean

# Ray Jobs client in /opt/canfar for canfar-lab's job tools (MCP job_submit /
# job_run / job_list, `canfar lab run|jobs`) in every session image; same pin as
# the cluster (config/ray-deps.txt). Clusters started from a session use
# ray-manager/ray-worker at this image's TAG: build releases with
# BUILD_TAG=<tag>; a "local" build falls back to latest (common-init.sh).
ARG TAG=local
ENV RAY_IMAGE_TAG=${TAG}
COPY config/ray-deps.txt /tmp/ray-deps.txt
COPY scripts/lib/install-ray-venv.sh /tmp/install-ray-venv.sh
RUN bash /tmp/install-ray-venv.sh /opt/canfar /tmp/ray-deps.txt \
    && /opt/canfar/bin/python -c "from ray.job_submission import JobSubmissionClient" \
    && chmod -R a+rwX /opt/canfar \
    && rm -f /tmp/ray-deps.txt /tmp/install-ray-venv.sh \
    && uv cache clean

# An unreleased canfar-lab wheel, when the build has one: sessions then run the
# same `canfar lab cluster` as ray-manager/ray-worker (both FROM this image).
COPY scripts/lib/install-ray-lab.sh config/ray-lab.txt /opt/astroai/lib/
RUN --mount=from=canfar-lab-dist,target=/tmp/canfar-lab-dist \
    chmod a+rx /opt/astroai/lib/install-ray-lab.sh \
    && bash /opt/astroai/lib/install-ray-lab.sh --wheel-only /opt/canfar \
        /opt/astroai/lib/ray-lab.txt /tmp/canfar-lab-dist

COPY scripts/lib/astroai-env-common.sh scripts/lib/astroai-ui.sh \
     scripts/lib/session_title.py scripts/lib/ray_head.py scripts/lib/canfar_owner_gate.py \
     scripts/astroai-whats-new.sh /opt/astroai/lib/
COPY scripts/canfar-verify.sh scripts/canfar-verify-agents.sh scripts/bootstrap-canfar-registry.sh scripts/bootstrap-ray-manager-env.sh scripts/upgrade-cadc-tools.sh scripts/peek /opt/astroai/bin/
RUN chmod a+rx /opt/astroai/bin/* /opt/astroai/lib/* \
    && ln -sf /opt/astroai/bin/peek /usr/local/bin/peek \
    && test -x /usr/local/bin/assert-image-python

COPY docs/USAGE.md /opt/astroai/USAGE.md
COPY config/whats-new.txt /opt/astroai/whats-new.txt
