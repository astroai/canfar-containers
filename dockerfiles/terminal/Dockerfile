# syntax=docker/dockerfile:1
# AstroAI terminal: browser shell via ghostty-web + tmux (Harbor: astroai/terminal).

ARG REGISTRY=images.canfar.net
ARG OWNER=astroai
ARG BASE_NAME=base
ARG TAG=local
ARG STARSHIP_VERSION=1.27.0
ARG STARSHIP_SHA256_X64=10c8eb4cb3b761d9bf59ea828444c2dab36c900b7d69a69e08814b286969df89
ARG STARSHIP_SHA256_ARM64=341f5cbf24699fa0b27ec88965ad25f862ea09e15d35a543fd6ffdff1d2aa00d
# 0.4.0 stubs getHyperlinkUri()→null (OSC 8 links dead). next.20 wires the WASM URI API.
ARG GHOSTTY_WEB_VERSION=0.4.0-next.25.g835eb27
ARG NODE_PTY_VERSION=1.1.0
ARG WS_VERSION=8.23.1

FROM ${REGISTRY}/${OWNER}/${BASE_NAME}:${TAG}

ARG STARSHIP_VERSION
ARG STARSHIP_SHA256_X64
ARG STARSHIP_SHA256_ARM64
ARG GHOSTTY_WEB_VERSION
ARG NODE_PTY_VERSION
ARG WS_VERSION

LABEL io.canfar.skaha.session.type="contributed" \
      org.opencontainers.image.title="AstroAI Terminal" \
      org.opencontainers.image.description="Browser terminal (ghostty-web + tmux) for CANFAR"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

RUN apt-get update && apt-get install -y --no-install-recommends \
    tmux \
    && rm -rf /var/lib/apt/lists/*

RUN ARCH="$(uname -m)" \
    && case "${ARCH}" in \
        x86_64) TRIPLE=x86_64-unknown-linux-musl; SHA256="${STARSHIP_SHA256_X64}" ;; \
        aarch64) TRIPLE=aarch64-unknown-linux-musl; SHA256="${STARSHIP_SHA256_ARM64}" ;; \
        *) echo "unsupported arch: ${ARCH}" >&2; exit 1 ;; \
       esac \
    && TARBALL="starship-${TRIPLE}.tar.gz" \
    && curl -fsSL -o "${TARBALL}" \
        "https://github.com/starship/starship/releases/download/v${STARSHIP_VERSION}/${TARBALL}" \
    && echo "${SHA256}  ${TARBALL}" | sha256sum -c - \
    && tar -xzf "${TARBALL}" -C /usr/local/bin \
    && rm "${TARBALL}" \
    && starship --version \
    && { printf '%s\n' \
        '# Bash-only (/etc/profile sources profile.d for all login shells, including sh).' \
        'if [ -z "${BASH_VERSION:-}" ]; then' \
        '    return 0 2>/dev/null || exit 0' \
        'fi' \
        'export STARSHIP_CONFIG=/etc/starship.toml'; \
       /usr/local/bin/starship init bash --print-full-init; \
    } > /etc/profile.d/starship.sh \
    && chmod a+r /etc/profile.d/starship.sh

RUN printf '%s\n' \
    'set -g default-shell /bin/bash' \
    'set -g mouse on' \
    'set -g history-limit 50000' \
    'set -g status-interval 5' \
    'set -g status-position top' \
    'set -g status-left-length 20' \
    'set -g status-left "#[fg=colour117,bold]AstroAI"' \
    'set -g status-right "#[fg=colour245]#{host_short}"' \
    'setw -g window-status-format " #[fg=colour245,bold]#I#[fg=colour245]:#[fg=colour252]#W "' \
    'setw -g window-status-current-format " #[fg=colour117,bold]#I#[fg=colour117]:#[fg=colour255,bold]#W "' \
    'setw -g window-status-separator ""' \
    'set -s set-clipboard on' \
    'set -g allow-passthrough on' \
    'set -g focus-events on' \
    'set -g aggressive-resize on' \
    'set -s escape-time 10' \
    'set -g base-index 1' \
    'setw -g pane-base-index 1' \
    'setw -g mode-keys vi' \
    'bind-key -T copy-mode-vi v send-keys -X begin-selection' \
    'bind-key -T copy-mode-vi y send-keys -X copy-pipe-and-cancel "/opt/astroai/bin/osc52-copy"' \
    'bind-key -T copy-mode-vi Enter send-keys -X copy-pipe-and-cancel "/opt/astroai/bin/osc52-copy"' \
    'bind-key -T copy-mode-vi MouseDragEnd1Pane send-keys -X copy-pipe-and-cancel "/opt/astroai/bin/osc52-copy"' \
    'bind-key -T copy-mode MouseDragEnd1Pane send-keys -X copy-pipe-and-cancel "/opt/astroai/bin/osc52-copy"' \
    'bind-key m set -g mouse \; display-message "mouse #{?mouse,on,off} (off = native browser select)"' \
    > /etc/tmux.conf \
    && if tmux -V | awk '{ver=$2; gsub(/[^0-9.].*/,"",ver); split(ver,a,"."); exit !(a[1]>3 || (a[1]==3 && a[2]+0>=2))}'; then \
         printf '%s\n' 'set -as terminal-features ",*:clipboard"' >> /etc/tmux.conf; \
       fi

ENV PATH="/opt/astroai/bin:${PATH}"

# Session kind for common-init / agent setup policy (also set in startup-terminal.sh).
ENV ASTROAI_SESSION_KIND=terminal

COPY scripts/osc52-copy /opt/astroai/bin/osc52-copy
RUN chmod a+rx /opt/astroai/bin/osc52-copy

COPY config/starship.toml /etc/starship.toml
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

COPY scripts/common-init.sh scripts/startup-terminal.sh /cadc/
COPY scripts/skaha-startup-terminal.sh /skaha/startup.sh
RUN chmod a+rx /cadc/*.sh /skaha/startup.sh

EXPOSE 5000

HEALTHCHECK --interval=30s --timeout=10s --start-period=15s --retries=3 \
    CMD curl -fsS http://127.0.0.1:5000/ >/dev/null

WORKDIR /tmp
CMD ["/skaha/startup.sh"]
