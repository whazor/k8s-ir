"""A fresh TLS API must enforce resource, namespace and verb boundaries."""
import json
import os
from pathlib import Path

from client import Client

config = json.loads(Path(os.environ["KUBECONFIG"]).read_text())
tokens = {item["name"]: item["user"]["token"] for item in config["users"]}
admin, reader = tokens["system:admin"], tokens["reader"]
api = Client()
base = "/apis/rbac.authorization.k8s.io/v1"
scoped = base + "/namespaces/default"
path = "/api/v1/namespaces/default/configmaps"
for token, code, reason in [(None, 401, "Unauthorized"), ("unknown", 401, "Unauthorized"), (reader, 403, "Forbidden")]:
    status = json.loads(api(path, token=token, expected=code))
    assert status["kind"] == "Status" and status["apiVersion"] == "v1" and status["status"] == "Failure"
    assert status["code"] == code and status["reason"] == reason and status["message"], status
api(path, "POST", {"metadata": {"name": "a"}}, 201, admin)
role = {"metadata": {"name": "read"}, "rules": [
    {"verbs": ["get", "list"], "apiGroups": [""], "resources": ["configmaps"], "resourceNames": ["a"]}]}
binding = {"metadata": {"name": "allow"},
           "roleRef": {"apiGroup": "rbac.authorization.k8s.io", "kind": "Role", "name": "read"},
           "subjects": [{"kind": "User", "name": "reader"}]}
api(scoped + "/roles", "POST", role, 201, admin)
api(scoped + "/rolebindings", "POST", binding, 201, admin)
assert api(path + "/a", token=reader)["metadata"]["name"] == "a"
api(path + "?fieldSelector=metadata.name%3Db", token=reader, expected=403)
assert [o["metadata"]["name"] for o in api(path + "?fieldSelector=metadata.name%3Da", token=reader)["items"]] == ["a"]
api(path, token=reader, expected=403)
api(path + "/b", token=reader, expected=403)
review = "/apis/authorization.k8s.io/v1/selfsubjectaccessreviews"
for name, allowed in (("a", True), ("b", False)):
    attrs = {"resource": "configmaps", "namespace": "default", "verb": "get", "name": name}
    result = api(review, "POST", {"spec": {"resourceAttributes": attrs}}, 201, reader)
    assert result["status"]["allowed"] is allowed, result
auth = "/apis/authentication.k8s.io/v1/tokenreviews"
api(auth, "POST", {"spec": {"token": reader}}, 403, reader)
result = api(auth, "POST", {"spec": {"token": reader}}, 201, admin)
assert result["status"] == {"authenticated": True, "user": {"username": "reader"}}
assert reader not in json.dumps(result)
result = api(auth, "POST", {"spec": {"token": "unknown"}}, 201, admin)
assert not result["status"]["authenticated"]
api(auth, expected=405, token=admin)
api(path.replace("default", "kube-system") + "/a", token=reader, expected=403)
api(path + "/a", "DELETE", token=reader, expected=403)
api(scoped + "/rolebindings/allow", "DELETE", token=admin)
api(path + "/a", token=reader, expected=403)
role["rules"] = [{"verbs": ["list"], "apiGroups": [""], "resources": ["configmaps"]}]
binding["roleRef"]["kind"] = "ClusterRole"
api(base + "/clusterroles", "POST", role, 201, admin)
api(base + "/clusterrolebindings", "POST", binding, 201, admin)
api("/api/v1/configmaps", token=reader)
api(path + "?watch=true", token=reader, expected=403)
api("/api/v1/secrets", token=reader, expected=403)
