# syntax=docker/dockerfile:1
# AstroAI openresearch: OpenResearch (orx) autoresearch dashboard.
# Compiles the latest commit of alphaXiv/openresearch-cli (default branch).
# The desktop/GTK feature stays off. Debian's rustc is too old for current
# crates, so the builder is the floating official Rust image.
# Proxies :4791 → :5000; embeds ghostty-web at /astroai-terminal/.

ARG REGISTRY=images.canfar.net
ARG OWNER=astroai
ARG BASE_NAME=base
ARG TAG=local
# Keep in sync with dockerfiles/terminal/Dockerfile.
ARG GHOSTTY_WEB_VERSION=0.4.0-next.25.g835eb27
ARG NODE_PTY_VERSION=1.1.0
ARG WS_VERSION=8.23.1

# orx embeds its web UI (ui/dist), so build that first, as upstream CI does:
# node 22, the pnpm pinned in ui/package.json, frozen lockfile, vite build.
FROM node:22-bookworm AS orx-src
# vite's build ran out of V8 heap (Node's default limit, sized from host RAM)
# once the UI grew; give it room explicitly.
ENV COREPACK_ENABLE_DOWNLOAD_PROMPT=0 \
    NODE_OPTIONS=--max-old-space-size=6144
# Rebuild these stages when the default branch moves.
ADD https://api.github.com/repos/alphaXiv/openresearch-cli/git/refs/heads/main /tmp/orx-head.json
RUN test -s /tmp/orx-head.json \
    && git clone --depth 1 https://github.com/alphaXiv/openresearch-cli.git /tmp/orx \
    && git -C /tmp/orx rev-parse HEAD \
    && cd /tmp/orx/ui \
    && corepack enable \
    && pnpm install --frozen-lockfile \
    && pnpm exec vite build \
    && test -f dist/index.html \
    && rm -rf node_modules

FROM rust:1-bookworm AS orx
COPY --from=orx-src /tmp/orx /tmp/orx
RUN cargo build --release --locked --manifest-path /tmp/orx/Cargo.toml \
    && install -D -m 0755 /tmp/orx/target/release/orx /out/orx

FROM ${REGISTRY}/${OWNER}/${BASE_NAME}:${TAG}

ARG GHOSTTY_WEB_VERSION
ARG NODE_PTY_VERSION
ARG WS_VERSION

LABEL io.canfar.skaha.session.type="contributed" \
      org.opencontainers.image.title="AstroAI OpenResearch" \
      org.opencontainers.image.description="OpenResearch (orx) autoresearch dashboard for CANFAR" \
      org.opencontainers.image.source="https://github.com/alphaXiv/openresearch-cli" \
      org.opencontainers.image.version="main"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]
COPY --from=orx /out/orx /opt/astroai/bin/orx
RUN /opt/astroai/bin/orx --version

# ghostty-web sidecar (same stack as astroai/terminal; proxy mounts /astroai-terminal/).
RUN apt-get update && apt-get install -y --no-install-recommends tmux \
    && rm -rf /var/lib/apt/lists/* \
    && printf '%s\n' \
        'set -g default-shell /bin/bash' \
        'set -g mouse on' \
        'set -g history-limit 50000' \
        'set -g status-position top' \
        'set -g status-left "#[fg=colour117,bold]AstroAI "' \
        'set -g status-right "#[fg=colour245]#{host_short}"' \
        'set -s escape-time 10' \
        > /etc/tmux.conf

COPY scripts/ghostty-web-server.mjs /opt/ghostty-web/server.mjs
COPY scripts/ghostty-web-client.mjs /opt/ghostty-web/client.mjs
COPY scripts/canfar-owner-gate.mjs /opt/ghostty-web/canfar-owner-gate.mjs
RUN chmod a+r /opt/ghostty-web/server.mjs /opt/ghostty-web/client.mjs \
    && npm install --omit=dev --prefix /opt/ghostty-web \
        "ghostty-web@${GHOSTTY_WEB_VERSION}" \
        "@lydell/node-pty@${NODE_PTY_VERSION}" \
        "ws@${WS_VERSION}" \
    && test -f /opt/ghostty-web/node_modules/ghostty-web/dist/ghostty-web.js \
    && test -f /opt/ghostty-web/node_modules/ghostty-web/ghostty-vt.wasm \
    && (cd /opt/ghostty-web && node -e 'require("@lydell/node-pty").spawn("/bin/sh", ["-c", "exit 0"], {}).onExit((e) => process.exit(e.exitCode))') \
    && chmod -R a+rX /opt/ghostty-web \
    && npm cache clean --force

ENV PATH="/opt/astroai/bin:${PATH}" \
    ORX_NO_UPDATE_CHECK=1 \
    ASTROAI_SESSION_KIND=openresearch

COPY scripts/lib/orx-canfar-proxy.py \
     scripts/lib/astroai_lab_dock.py \
     scripts/lib/agent-wizard.py scripts/lib/orx-wire-compute.py \
     scripts/lib/session_title.py /opt/astroai/lib/
COPY scripts/common-init.sh scripts/startup-openresearch.sh /cadc/
COPY scripts/skaha-startup-openresearch.sh /skaha/startup.sh
RUN chmod a+rx /opt/astroai/lib/orx-canfar-proxy.py /opt/astroai/lib/agent-wizard.py \
        /opt/astroai/lib/orx-wire-compute.py /opt/astroai/lib/session_title.py \
        /cadc/*.sh /skaha/startup.sh

EXPOSE 5000

HEALTHCHECK --interval=30s --timeout=10s --start-period=20s --retries=3 \
    CMD curl -fsS http://127.0.0.1:5000/ >/dev/null

WORKDIR /tmp
CMD ["/skaha/startup.sh"]
