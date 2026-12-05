"""Build-time smoke test: the CANFAR autoscaler loads inside the Ray venv.

Run by the ray-worker and ray-manager Dockerfiles with /opt/canfar/bin/python
python. It fails the build when the installed canfar-lab predates the
pool-based provider, when the cluster YAML it writes no longer passes Ray's
own schema, or when Ray's BatchingNodeProvider contract changed under it.
No network: Skaha is replaced by a stub.
"""

from __future__ import annotations

import os
import sys
import tempfile
from pathlib import Path


class StubOps:
    """Just enough of CanfarOps for one scale-up."""

    def __init__(self) -> None:
        self.created: list[dict] = []
        self.rows: list[dict] = []

    def list_headless_sessions(self, *, name_prefix: str) -> list[dict]:
        return [r for r in self.rows if r["name"].startswith(name_prefix)]

    def create_headless(self, **kw):  # noqa: ANN003, ANN201
        from canfar_workload.canfar_ops import SessionLaunch

        self.created.append(kw)
        out = []
        for i in range(kw["replicas"]):
            name = f"{kw['name']}-{i + 1}" if kw["replicas"] > 1 else kw["name"]
            sid = f"stub{len(self.rows)}"
            self.rows.append({"id": sid, "name": name, "status": "Pending"})
            out.append(SessionLaunch(sid, name))
        return out

    def destroy(self, sid: str) -> bool:
        self.rows = [r for r in self.rows if r["id"] != sid]
        return True

    def session_logs(self, sid: str) -> str:
        return ""


def main() -> int:
    home = Path(tempfile.mkdtemp(prefix="as-smoke-"))
    os.environ["HOME"] = str(home)
    os.environ.setdefault("RAY_IMAGE_TAG", "smoke")
    os.environ.setdefault("RAY_NODE_IP_ADDRESS", "10.0.0.1")

    import ray
    from ray.autoscaler._private.util import validate_config
    from ray.autoscaler.batching_node_provider import BatchingNodeProvider
    from ray.autoscaler.tags import TAG_RAY_NODE_KIND, TAG_RAY_USER_NODE_TYPE

    try:
        from canfar_workload import autoscaler, cluster_config
        from canfar_workload.pools import parse_pool_spec
    except ImportError as exc:
        print(
            f"canfar-lab lacks the pool-based autoscaler ({exc}). Pass a newer "
            "wheel via the canfar-lab-dist context or release canfar-lab >= 0.10.0.",
            file=sys.stderr,
        )
        return 1

    assert issubclass(autoscaler.CanfarNodeProvider, BatchingNodeProvider), (
        "CanfarNodeProvider is not a Ray BatchingNodeProvider (Ray import failed?)"
    )
    config = cluster_config.ClusterConfig(
        pools={"cpu-io": parse_pool_spec("cpu-io"), "mem-xl": parse_pool_spec("mem-xl")}
    )
    path = cluster_config.save_cluster_config(config, ray_version=ray.__version__)
    import yaml

    doc = yaml.safe_load(config.yaml_path.read_text())
    validate_config(doc)  # Ray's own JSON schema (additionalProperties: false)

    ops = StubOps()
    provider_config = dict(doc["provider"])
    provider_config["_ops"] = ops
    provider = autoscaler.CanfarNodeProvider(provider_config, doc["cluster_name"])
    nodes = provider.non_terminated_nodes({})
    assert autoscaler.HEAD_NODE_ID in nodes, nodes
    provider.create_node(
        {}, {TAG_RAY_USER_NODE_TYPE: "cpu-io", TAG_RAY_NODE_KIND: "worker"}, 2
    )
    provider.post_process()
    assert ops.created and ops.created[0]["replicas"] == 2, ops.created
    env = ops.created[0]["env"]
    assert env.get("RAY_AUTH_MODE") == "token", env
    assert not any(k.startswith("CANFAR_REGISTRY") for k in env), sorted(env)
    assert ops.created[0].get("cores") is None, "cpu-io should launch flexible"
    nodes = provider.non_terminated_nodes({})
    assert len(nodes) == 3, nodes
    print(f"autoscaler smoke OK: ray {ray.__version__}, config {path}, {len(nodes) - 1} workers")
    return 0


if __name__ == "__main__":
    sys.exit(main())
