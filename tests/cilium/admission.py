"""Authorization must survive patches, workload templates and wildcard RBAC."""

import json
import os
from pathlib import Path

from client import Client

users = json.loads(Path(os.environ["KUBECONFIG"]).read_text())["users"]
tokens = {u["name"]: u["user"]["token"] for u in users}
admin, agent = tokens["system:admin"], tokens["agent"]
api = Client()
rbac = "/apis/rbac.authorization.k8s.io/v1"
api(
    rbac + "/clusterroles",
    "POST",
    {"metadata": {"name": "editor"}, "rules": [{"apiGroups": ["*"], "resources": ["*"], "verbs": ["*"]}]},
    201,
    admin,
)
api(
    rbac + "/clusterrolebindings",
    "POST",
    {
        "metadata": {"name": "delegate"},
        "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "ClusterRole", "name": "editor"},
        "subjects": [{"kind": "User", "name": "agent"}],
    },
    201,
    admin,
)
cnp = "/apis/cilium.io/v2/namespaces/default/ciliumnetworkpolicies"
policy = {"metadata": {"name": "restricted"}, "spec": {"endpointSelector": {}, "ingress": [{}]}}
api(cnp, "POST", policy, 403, agent)
# A server without kernel enforcement must refuse even an admin policy.
api(cnp, "POST", policy, 403, admin)
assert api(cnp, token=admin)["items"] == []
netpol = "/apis/networking.k8s.io/v1/namespaces/default/networkpolicies"
standard = {"metadata": {"name": "isolate"}, "spec": {"podSelector": {}}}
api(netpol, "POST", standard, 403, agent)
api(netpol, "POST", standard, 403, admin)
api(netpol + "/isolate", "DELETE", None, 403, agent)
assert api(netpol, token=admin)["items"] == []
pods = "/api/v1/namespaces/default/pods"
pod = {
    "metadata": {"name": "agent", "labels": {"authentik.home.arpa/oidc": "allow"}},
    "spec": {"containers": [{"name": "agent", "image": "test"}]},
}
api(pods, "POST", pod, 201, agent)
for key in ["egress.home.arpa/github", "db.home.arpa/pg"]:
    patch = {"metadata": {"labels": {key: "allow"}}}
    api(pods + "/agent", "PATCH", patch, 403, agent)
    assert key not in api(pods + "/agent", token=admin)["metadata"]["labels"]
pod["metadata"]["labels"] = {"db.home.arpa/pg": "pg-example"}
api(
    "/apis/apps/v1/namespaces/default/deployments",
    "POST",
    {
        "metadata": {"name": "escalate"},
        "spec": {"replicas": 1, "selector": {"matchLabels": pod["metadata"]["labels"]}, "template": pod},
    },
    403,
    agent,
)
api(pods + "/agent", "PATCH", {"metadata": {"labels": pod["metadata"]["labels"]}}, 200, admin)
api(pods + "/agent", "PATCH", {"metadata": {"labels": {"app": "changed"}}}, 403, agent)
