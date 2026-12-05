# JupyterLab reads this file for LabApp traits (system /etc/jupyter).
# LabApp.app_name is a class attribute, not a configurable trait — setting it
# via c.LabApp.app_name crashes JupyterLab 4 with "Trait, app_name, not found."
# In Studio (scripts/startup-studio.sh) JupyterLab runs inside a tab; the
# browser tab title comes from studio-canfar-proxy.py (ASTROAI_TAB_TITLE).
c = get_config()  # noqa: F821
