"""Exercise the same kubectl paths as the browser without booting a VM."""
import http.client
import json
import os
import subprocess
from urllib.parse import urlsplit

from client import Client

url = os.environ["K8S_IR_URL"]
api = Client()
pods = "/api/v1/namespaces/default/pods"
deployments = "/apis/apps/v1/namespaces/default/deployments"
table = "application/json;as=Table;v=v1;g=meta.k8s.io,application/json"
kubectl = [os.environ["KUBECTL"], "--server", url]


def cli(*args):
    return subprocess.check_output([*kubectl, *args], text=True, timeout=12)


assert api(pods, accept=table)["rows"] == []
labels = {"app": "sample"}
api(deployments, "POST", {
    "apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "sample"},
    "spec": {"replicas": 1, "selector": {"matchLabels": labels}, "template": {
        "metadata": {"labels": labels},
        "spec": {"containers": [{"name": "web", "image": "example"}]},
    }},
}, 201)
pod, = api(pods)["items"]
name = pod["metadata"]["name"]
path = pods + "/" + name
assert cli("get", "po").splitlines()[0].split() == ["NAME", "READY", "STATUS", "RESTARTS", "AGE"]
assert json.loads(cli("get", "po", name, "-o", "json")) == pod
listing = api(pods + "?labelSelector=app%3Dsample", accept=table)
assert listing["kind"] == "Table"
assert listing["rows"][0]["cells"][:2] == [name, "0/1"]
assert api(path, accept=table)["rows"][0]["object"] == pod

watch = http.client.HTTPConnection(urlsplit(url).netloc, timeout=5)
watch.request("GET", pods + "?watch=true&resourceVersion=" + listing["metadata"]["resourceVersion"],
              headers={"Accept": table})
stream = watch.getresponse()
assert stream.status == 200
with subprocess.Popen([*kubectl, "rollout", "status", "deploy/sample", "--timeout=8s"],
                      stdout=subprocess.PIPE, text=True) as rollout:
    assert "Waiting for deployment" in rollout.stdout.readline()
    api(path + "/status", "PATCH", {"status": {
        "phase": "Running", "reason": None,
        "conditions": [{"type": "Ready", "status": "True"}],
        "containerStatuses": [{"name": "web", "ready": True, "restartCount": 2}],
    }})
    result, _ = rollout.communicate(timeout=10)
    assert rollout.returncode == 0 and "successfully rolled out" in result, result
event = json.loads(stream.readline())
assert event["type"] == "MODIFIED"
assert event["object"]["rows"][0]["cells"][:4] == [name, "1/1", "Running", 2]
watch.close()
assert "condition met" in cli("wait", "--for=condition=Ready", "pod", "--all", "--timeout=5s")
assert "condition met" in cli("wait", "--for=condition=Available", "deploy/sample", "--timeout=5s")
assert "NODE" in cli("get", "pods", "-o", "wide")


def ready(pod):
    api(pods + "/" + pod["metadata"]["name"] + "/status", "PATCH", {"status": {
        "phase": "Running", "conditions": [{"type": "Ready", "status": "True"}],
    }})


def check_surge(previous):
    current = api(pods)["items"]
    assert len(current) == 2 and previous in current, current
    replacement, = [item for item in current if item != previous]
    status = api(deployments + "/sample")["status"]
    assert status["replicas"] == 2 and status["updatedReplicas"] == 1, status
    assert status["availableReplicas"] == 1 and status["unavailableReplicas"] == 0, status
    return replacement


original = api(path)
cli("rollout", "restart", "deploy/sample")
replacement = check_surge(original)
ready(replacement)
replacement, = api(pods)["items"]
assert replacement["metadata"]["uid"] != original["metadata"]["uid"]
assert api(deployments + "/sample")["status"]["availableReplicas"] == 1

# A second bad update must not discard the serving Pod. Revert without
# creating another Pod or colliding with the retained ReplicaSet's name.
for version in ("bad", "worse"):
    api(deployments + "/sample", "PATCH", {"spec": {"template": {"metadata": {"labels": {"v": version}}}}})
    check_surge(replacement)
api(deployments + "/sample", "PATCH", {"spec": {"template": {"metadata": {"labels": {"v": None}}}}})
assert api(pods)["items"] == [replacement]
assert api(deployments + "/sample")["status"]["updatedReplicas"] == 1

# Recreate opts out of overlap.
api(deployments + "/sample", "PATCH", {"spec": {"strategy": {"type": "Recreate"},
    "template": {"metadata": {"labels": {"v": "recreate"}}}}})
fresh, = api(pods)["items"]
assert fresh["metadata"]["uid"] != replacement["metadata"]["uid"]
assert api(deployments + "/sample")["status"]["availableReplicas"] == 0

api(deployments + "/sample", "PATCH", {"spec": {"replicas": 2}})
first, second = api(pods)["items"]
api(pods + "/" + first["metadata"]["name"] + "/status", "PATCH", {"status": {
    "phase": "Running", "conditions": [{"type": "Ready", "status": "True"}],
}})
status = api(deployments + "/sample")["status"]
assert status["availableReplicas"] == status["unavailableReplicas"] == 1, status
assert next(c for c in status["conditions"] if c["type"] == "Available")["status"] == "False"
api(deployments + "/sample", "PATCH", {"spec": {"replicas": 0}})
assert not api(pods)["items"]
assert "condition met" in cli("wait", "--for=condition=Available", "deploy/sample", "--timeout=5s")

# Two replicas roll one at a time under the default percentage budgets.
sample = deployments + "/sample"
api(sample, "PATCH", {"spec": {"strategy": None, "replicas": 2}})
for item in api(pods)["items"]:
    ready(item)
api(sample, "PATCH", {"spec": {"template": {"metadata": {"labels": {"v": "next"}}}}})
for count in (1, 2):
    status = api(sample)["status"]
    assert status["replicas"] == 3 and status["updatedReplicas"] == count, status
    assert status["availableReplicas"] == 2, status
    pending, = [p for p in api(pods)["items"] if p["status"]["phase"] == "Pending"]
    assert pending["metadata"]["labels"]["v"] == "next"
    ready(pending)
status = api(sample)["status"]
assert status["replicas"] == status["updatedReplicas"] == status["readyReplicas"] == 2, status

# With zero surge, release a slot before scheduling a replacement.
api(sample, "PATCH", {"spec": {"strategy": {"type": "RollingUpdate",
    "rollingUpdate": {"maxSurge": 0, "maxUnavailable": 1}},
    "template": {"metadata": {"labels": {"v": "last"}}}}})
status = api(sample)["status"]
assert status["replicas"] == 2 and status["updatedReplicas"] == status["readyReplicas"] == 1, status
api(sample, "DELETE")
assert not api(pods)["items"]
assert not api("/apis/apps/v1/namespaces/default/replicasets")["items"]
