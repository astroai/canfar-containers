# Minimal JupyterLab config for CANFAR sessions.
import os
import runpy
import sys

# Apply scratch-backed cache env before the server starts (no login shell needed).
_env_helper = "/etc/astroai-lab/jupyter_astroai_scratch_env.py"
if os.path.isfile(_env_helper):
    try:
        runpy.run_path(_env_helper)
    except Exception as exc:  # noqa: BLE001 — best-effort helper; env loads normally
        print(f"astroai-lab scratch env helper failed: {exc}", file=sys.stderr)

c = get_config()  # noqa: F821

c.ServerApp.ip = "0.0.0.0"
c.ServerApp.open_browser = False
c.ServerApp.allow_origin = "*"
c.ServerApp.disable_check_xsrf = True
c.ServerApp.trust_xheaders = True
c.ServerApp.root_dir = os.environ.get("WORK") or os.path.join(
    os.environ.get("SCRATCH", "/scratch"), "src"
)
c.ServerApp.log_level = "WARN"
c.FileContentsManager.delete_to_trash = False
c.InlineBackend.figure_formats = {"png", "jpeg", "svg", "pdf"}

# Studio (scripts/startup-studio.sh) starts Jupyter on loopback behind
# studio-canfar-proxy.py and passes --ServerApp.token='' on the command line.
c.PasswordIdentityProvider.hashed_password = ""
_token = os.environ.get("JUPYTER_TOKEN", "")
if _token:
    c.IdentityProvider.token = _token

# JupyterLab defaults to /bin/sh when SHELL is unset; astroai.sh requires bash.
c.ServerApp.terminado_settings = {"shell_command": ["/bin/bash", "-l"]}
