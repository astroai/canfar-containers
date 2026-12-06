# syntax=docker/dockerfile:1
# Ray Manager — fat interactive base + Ray head + contributed UI (port 5000).

ARG REGISTRY=images.canfar.net
ARG OWNER=astroai
ARG TAG=local

# Optional canfar-lab wheel(s) newer than PyPI (bake context canfar-lab-dist).
FROM scratch AS canfar-lab-dist

FROM ${REGISTRY}/${OWNER}/base:${TAG}

ARG TAG=local

LABEL io.canfar.skaha.session.type="contributed"
LABEL org.opencontainers.image.title="AstroAI Ray Manager" \
      org.opencontainers.image.description="Ray head and cluster manager for CANFAR (headless by default)" \
      org.opencontainers.image.version="${TAG}"

ENV RAY_IMAGE_TAG=${TAG}
ENV BUILD_TAG=${TAG}

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Ray, canfar-lab and the manager app all run from base's /opt/canfar: the
# same venv and Ray pin (config/ray-deps.txt) as ray-worker, no second copy.
# ASTROAI_RAY_VENV names it for the scripts.
ENV ASTROAI_RAY_VENV=/opt/canfar

# 1. The manager app's web deps, then canfar-lab within config/ray-lab.txt
#    (or an unreleased wheel) and the build-time checks.
COPY scripts/lib/install-ray-lab.sh scripts/lib/ray-autoscaler-smoke.py /opt/astroai/lib/
COPY config/ray-lab.txt /opt/astroai/lib/ray-lab.txt
RUN --mount=from=canfar-lab-dist,target=/tmp/canfar-lab-dist \
    chmod a+rx /opt/astroai/lib/install-ray-lab.sh \
    && uv pip install --python /opt/canfar \
        fastapi "uvicorn[standard]" python-multipart httpx websockets \
    && bash /opt/astroai/lib/install-ray-lab.sh /opt/canfar /opt/astroai/lib/ray-lab.txt \
        /tmp/canfar-lab-dist \
    && /opt/canfar/bin/python /opt/astroai/lib/ray-autoscaler-smoke.py \
    && /opt/canfar/bin/canfar-lab cluster --help >/dev/null \
    && /opt/canfar/bin/canfar-lab autoscaler --help >/dev/null \
    && printf '%s\n' \
        '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}' \
        '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
        | /opt/canfar/bin/canfar-lab mcp serve \
        | grep -q cluster_start \
    && /opt/canfar/bin/python -c "import fastapi, uvicorn, multipart, httpx, websockets, ray" \
    && uv cache clean

ENV PATH="/opt/canfar/bin:${PATH}"

COPY ray/worker/start-worker.sh /opt/astroai/bin/start-ray-worker.sh
COPY scripts/ray-head-start.sh /opt/astroai/bin/ray-head-start.sh
COPY scripts/ray-network-probe.sh /opt/astroai/bin/ray-network-probe.sh
COPY scripts/lib/ray-version.sh /opt/astroai/lib/ray-version.sh
COPY scripts/lib/session_title.py /opt/astroai/lib/session_title.py
COPY examples/ray/ /opt/astroai/examples/ray/
COPY ray/manager/ /opt/astroai/ray-manager/
COPY scripts/startup-ray-manager.sh /skaha/startup.sh
RUN chmod a+rx /opt/astroai/bin/start-ray-worker.sh /opt/astroai/bin/ray-head-start.sh \
    /opt/astroai/bin/ray-network-probe.sh /opt/astroai/lib/ray-version.sh \
    /opt/astroai/lib/session_title.py \
    /skaha/startup.sh

EXPOSE 5000

HEALTHCHECK --interval=30s --timeout=10s --start-period=30s --retries=3 \
    CMD curl -fsS http://127.0.0.1:5000/healthz >/dev/null

WORKDIR /tmp
CMD ["/skaha/startup.sh"]
