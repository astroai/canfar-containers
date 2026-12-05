# syntax=docker/dockerfile:1
# Ray worker: a thin layer on base. Headless CPU or GPU session (CANFAR gpu=N
# at launch) that joins the head through the env contract in docs/RAY.md.
# Ray runs from base's /opt/canfar (ray[default] at the config/ray-deps.txt
# pin, canfar-lab), the same venv as ray-manager: one cluster ABI.

ARG REGISTRY=images.canfar.net
ARG OWNER=astroai
ARG TAG=local

# Optional canfar-lab wheel(s) newer than PyPI (bake context canfar-lab-dist).
FROM scratch AS canfar-lab-dist

FROM ${REGISTRY}/${OWNER}/base:${TAG}

ARG TAG=local

LABEL io.canfar.skaha.session.type="headless"
LABEL org.opencontainers.image.title="AstroAI Ray Worker" \
      org.opencontainers.image.description="Ray worker node for CANFAR (headless)" \
      org.opencontainers.image.version="${TAG}"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# ASTROAI_RAY_VENV: the one venv that runs Ray (ray, python, canfar-lab).
ENV ASTROAI_RAY_VENV=/opt/canfar \
    PATH="/opt/canfar/bin:${PATH}" \
    RAY_IMAGE_TAG=${TAG}

COPY scripts/lib/install-ray-lab.sh scripts/lib/ray-autoscaler-smoke.py \
     scripts/lib/ray-version.sh /opt/astroai/lib/
COPY config/ray-lab.txt /opt/astroai/lib/ray-lab.txt
# Checks only (no .pyc left behind): the layer stays a few KB unless a newer
# canfar-lab wheel than base's has to go in.
RUN --mount=from=canfar-lab-dist,target=/tmp/canfar-lab-dist \
    export PYTHONDONTWRITEBYTECODE=1 \
    && chmod a+rx /opt/astroai/lib/install-ray-lab.sh /opt/astroai/lib/ray-version.sh \
    && bash /opt/astroai/lib/install-ray-lab.sh /opt/canfar /opt/astroai/lib/ray-lab.txt \
        /tmp/canfar-lab-dist \
    && /opt/canfar/bin/python /opt/astroai/lib/ray-autoscaler-smoke.py

COPY ray/worker/start-worker.sh /opt/astroai/bin/start-ray-worker.sh
COPY scripts/ray-head-start.sh scripts/ray-network-probe.sh /opt/astroai/bin/
COPY examples/ray/ /opt/astroai/examples/ray/
RUN chmod a+rx /opt/astroai/bin/start-ray-worker.sh /opt/astroai/bin/ray-head-start.sh \
    /opt/astroai/bin/ray-network-probe.sh

ENTRYPOINT ["/opt/astroai/bin/start-ray-worker.sh"]
