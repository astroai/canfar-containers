# AstroAI container stack — build with: docker buildx bake

variable "REGISTRY" {
  default = "images.canfar.net"
}

variable "OWNER" {
  default = "astroai"
}

variable "TAG" {
  default = "local"
}

# dsh for the Studio images: an exact version, or "newest" to resolve inside the
# build. `make build-studio` sets it to the newest release (scripts/dsh-newest.sh).
variable "DSH_VERSION" {
  default = "newest"
}

# Local canfar-lab wheel dir for the Studio and Ray images (empty: PyPI).
# make sets it to ../canfar-lab/dist when that holds a wheel.
variable "CANFAR_LAB_DIST" {
  default = ""
}

variable "PYTHON_VERSION" {
  default = "3.13"
}

# make build-all / release-push. python is a bake parent, not a Harbor image.
group "default" {
  targets = [
    "base",
    "improc",
    "specproc",
    "openscience",
    "openresearch",
    "ray-worker",
    "ray-manager",
    "studio",
    "improc-studio",
    "specproc-studio",
    "terminal",
  ]
}

# Same set as default. release-push bakes this group straight to Harbor.
group "release" {
  targets = [
    "base",
    "improc",
    "specproc",
    "openscience",
    "openresearch",
    "ray-worker",
    "ray-manager",
    "studio",
    "improc-studio",
    "specproc-studio",
    "terminal",
  ]
}

# Families. Not named improc/specproc: a group shadows the target of the same
# name, and `make build/improc` must build the single image.
group "improc-family" {
  targets = ["improc", "improc-studio"]
}

group "specproc-family" {
  targets = ["specproc", "specproc-studio"]
}

# Untagged bake parent. Never a Harbor image.
target "python" {
  context    = "./dockerfiles/python"
  dockerfile = "Dockerfile"
  args = {
    PYTHON_VERSION = "${PYTHON_VERSION}"
  }
}

target "base" {
  context    = "."
  dockerfile = "dockerfiles/base/Dockerfile"
  contexts = merge(
    { "astroai-python:${PYTHON_VERSION}" = "target:python" },
    CANFAR_LAB_DIST != "" ? { "canfar-lab-dist" = CANFAR_LAB_DIST } : {},
  )
  tags = ["${REGISTRY}/${OWNER}/base:${TAG}"]
  args = {
    PYTHON_VERSION = "${PYTHON_VERSION}"
    TAG            = "${TAG}"
  }
}

target "_interface" {
  context = "."
  contexts = {
    "${REGISTRY}/${OWNER}/base:${TAG}" = "target:base"
  }
  args = {
    REGISTRY  = "${REGISTRY}"
    OWNER     = "${OWNER}"
    BASE_NAME = "base"
    TAG       = "${TAG}"
  }
}

target "terminal" {
  inherits   = ["_interface"]
  dockerfile = "dockerfiles/terminal/Dockerfile"
  tags       = ["${REGISTRY}/${OWNER}/terminal:${TAG}"]
}

target "openresearch" {
  inherits   = ["_interface"]
  dockerfile = "dockerfiles/openresearch/Dockerfile"
  tags       = ["${REGISTRY}/${OWNER}/openresearch:${TAG}"]
}

target "openscience" {
  inherits   = ["_interface"]
  dockerfile = "dockerfiles/openscience/Dockerfile"
  tags       = ["${REGISTRY}/${OWNER}/openscience:${TAG}"]
}

# CANFAR Studio: dsh Chat + Terminal, JupyterLab, marimo, VS Code and Settings
# tabs (docs/STUDIO.md). An unreleased canfar-lab wheel:
#   --set studio.contexts.canfar-lab-dist=../canfar-lab/dist
target "studio" {
  inherits   = ["_interface"]
  dockerfile = "dockerfiles/studio/Dockerfile"
  contexts   = CANFAR_LAB_DIST != "" ? { "canfar-lab-dist" = CANFAR_LAB_DIST } : {}
  tags       = ["${REGISTRY}/${OWNER}/studio:${TAG}"]
  args = {
    DSH_VERSION = "${DSH_VERSION}"
  }
}

# Ray cluster images: both FROM base and run Ray from its /opt/canfar
# (one venv, one Ray pin). ray-worker is a thin layer (scripts, entrypoint).
target "ray-worker" {
  context    = "."
  dockerfile = "dockerfiles/ray-worker/Dockerfile"
  contexts = merge(
    { "${REGISTRY}/${OWNER}/base:${TAG}" = "target:base" },
    CANFAR_LAB_DIST != "" ? { "canfar-lab-dist" = CANFAR_LAB_DIST } : {},
  )
  tags = ["${REGISTRY}/${OWNER}/ray-worker:${TAG}"]
  args = {
    REGISTRY = "${REGISTRY}"
    OWNER    = "${OWNER}"
    TAG      = "${TAG}"
  }
}

target "ray-manager" {
  context    = "."
  dockerfile = "dockerfiles/ray-manager/Dockerfile"
  contexts = merge(
    { "${REGISTRY}/${OWNER}/base:${TAG}" = "target:base" },
    CANFAR_LAB_DIST != "" ? { "canfar-lab-dist" = CANFAR_LAB_DIST } : {},
  )
  tags = ["${REGISTRY}/${OWNER}/ray-manager:${TAG}"]
  args = {
    REGISTRY = "${REGISTRY}"
    OWNER    = "${OWNER}"
    TAG      = "${TAG}"
  }
}

# Headless astronomy image-processing CLIs (FITS/HDF5). Parent of improc-studio.
target "improc" {
  context    = "."
  dockerfile = "dockerfiles/improc/Dockerfile"
  contexts = {
    "${REGISTRY}/${OWNER}/base:${TAG}" = "target:base"
  }
  tags = ["${REGISTRY}/${OWNER}/improc:${TAG}"]
  args = {
    REGISTRY = "${REGISTRY}"
    OWNER    = "${OWNER}"
    TAG      = "${TAG}"
  }
}

# Ray worker on improc: tasks run in the improc science venv (node pool
# image=ray-worker-improc). Not in build-all: improc is large; build it when
# a pool needs it (make build-ray-worker-improc).
target "ray-worker-improc" {
  context    = "."
  dockerfile = "dockerfiles/ray-worker-improc/Dockerfile"
  contexts = {
    "${REGISTRY}/${OWNER}/improc:${TAG}" = "target:improc"
  }
  tags = ["${REGISTRY}/${OWNER}/ray-worker-improc:${TAG}"]
  args = {
    REGISTRY = "${REGISTRY}"
    OWNER    = "${OWNER}"
    TAG      = "${TAG}"
  }
}

# Studio on improc. Same Dockerfile as studio; improc is the default Python.
target "improc-studio" {
  context    = "."
  dockerfile = "dockerfiles/studio/Dockerfile"
  contexts = merge(
    { "${REGISTRY}/${OWNER}/improc:${TAG}" = "target:improc" },
    CANFAR_LAB_DIST != "" ? { "canfar-lab-dist" = CANFAR_LAB_DIST } : {},
  )
  tags = ["${REGISTRY}/${OWNER}/improc-studio:${TAG}"]
  args = {
    REGISTRY    = "${REGISTRY}"
    OWNER       = "${OWNER}"
    BASE_NAME   = "improc"
    TAG         = "${TAG}"
    DSH_VERSION = "${DSH_VERSION}"
  }
}

# Headless spectroscopy stack (in build-all / release). Vendors pPXF and MOOG —
# catalog image with redistribution caveats; see docs/OPERATORS.md.
target "specproc" {
  context    = "."
  dockerfile = "dockerfiles/specproc/Dockerfile"
  contexts = {
    "${REGISTRY}/${OWNER}/base:${TAG}" = "target:base"
  }
  tags = ["${REGISTRY}/${OWNER}/specproc:${TAG}"]
  args = {
    REGISTRY = "${REGISTRY}"
    OWNER    = "${OWNER}"
    TAG      = "${TAG}"
  }
}

# Studio on specproc. Same Dockerfile as studio; specproc is the default Python.
target "specproc-studio" {
  context    = "."
  dockerfile = "dockerfiles/studio/Dockerfile"
  contexts = merge(
    { "${REGISTRY}/${OWNER}/specproc:${TAG}" = "target:specproc" },
    CANFAR_LAB_DIST != "" ? { "canfar-lab-dist" = CANFAR_LAB_DIST } : {},
  )
  tags = ["${REGISTRY}/${OWNER}/specproc-studio:${TAG}"]
  args = {
    REGISTRY    = "${REGISTRY}"
    OWNER       = "${OWNER}"
    BASE_NAME   = "specproc"
    TAG         = "${TAG}"
    DSH_VERSION = "${DSH_VERSION}"
  }
}

