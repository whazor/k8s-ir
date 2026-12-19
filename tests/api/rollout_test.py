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
cli("rollout", "restart", "deploy/sample")
replacement, = api(pods)["items"]
assert replacement["metadata"]["uid"] != pod["metadata"]["uid"]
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
