# syntax=docker/dockerfile:1
# Ray worker on improc: Ray tasks run in the improc science venv (astropy,
# photutils, torch, sourcextractor++, ...), so a pool with
# image=ray-worker-improc runs image-processing tasks without a runtime_env.
# Joins the head through the same env contract as ray-worker
# (ray/worker/start-worker.sh, docs/RAY.md).
#
# Ray is installed INTO /opt/astroai/venv/improc with the exact pin from
# config/ray-deps.txt (cluster ABI: same Ray + PYTHON_VERSION as the head).
# /opt/astroai/venv/ray points at the improc venv so the worker scripts and
# version stamp work unchanged.

ARG REGISTRY=images.canfar.net
ARG OWNER=astroai
ARG TAG=local

FROM ${REGISTRY}/${OWNER}/improc:${TAG}

ARG TAG=local

LABEL io.canfar.skaha.session.type="headless"
LABEL org.opencontainers.image.title="AstroAI Ray Worker (improc)" \
      org.opencontainers.image.version="${TAG}"

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

COPY config/ray-deps.txt /tmp/
COPY scripts/lib/install-ray-venv.sh /opt/astroai/lib/install-ray-venv.sh
RUN chmod a+rx /opt/astroai/lib/install-ray-venv.sh \
    && test ! -e /opt/astroai/venv/ray \
    && assert-image-python /opt/astroai/venv/improc/bin/python \
    && bash /opt/astroai/lib/install-ray-venv.sh /opt/astroai/venv/improc /tmp/ray-deps.txt \
    && ln -s /opt/astroai/venv/improc /opt/astroai/venv/ray \
    && /opt/astroai/venv/improc/bin/python -c "import ray, astropy, numpy, torch; print('ray', ray.__version__, 'astropy', astropy.__version__, 'numpy', numpy.__version__)" \
    && rm -f /tmp/ray-deps.txt \
    && uv cache clean

ENV RAY_BIN=/opt/astroai/venv/improc/bin/ray \
    PYTHON_BIN=/opt/astroai/venv/improc/bin/python \
    RAY_IMAGE_TAG=${TAG}

COPY ray/worker/start-worker.sh /opt/astroai/bin/start-ray-worker.sh
COPY scripts/ray-network-probe.sh /opt/astroai/bin/ray-network-probe.sh
COPY scripts/lib/ray-version.sh /opt/astroai/lib/ray-version.sh
RUN chmod a+rx /opt/astroai/bin/start-ray-worker.sh /opt/astroai/bin/ray-network-probe.sh \
    /opt/astroai/lib/ray-version.sh

ENTRYPOINT ["/opt/astroai/bin/start-ray-worker.sh"]
