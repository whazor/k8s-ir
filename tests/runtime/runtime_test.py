"""Verify Pod watch events, successful exit and unavailable-image handling."""
import http.client
import json
import os
from pathlib import Path

from client import Client
from hello import run_pod

api = Client()
url = os.environ["K8S_IR_URL"]
path = "/api/v1/namespaces/default/pods"
revision = api(path)["metadata"]["resourceVersion"]
watch = http.client.HTTPConnection(url.split("//")[1], timeout=5)
watch.request("GET", path + "?watch=true&resourceVersion=" + revision)
stream = watch.getresponse()
assert stream.status == 200
run_pod(api, os.environ["K8S_IR_IMAGE"])
assert len(api("/api/v1/pods")["items"]) == 1
api("/api/v1/namespaces/default/pods/demo", "DELETE")
assert not api("/api/v1/pods")["items"]
for event_type, phase in [("ADDED", "Pending"), ("MODIFIED", "Succeeded"), ("DELETED", "Succeeded")]:
    event = json.loads(stream.readline())
    assert event["type"] == event_type, event
    assert event["object"]["status"]["phase"] == phase, event
    assert event["object"]["spec"]["nodeName"] == "local"
stream.close()
watch.close()
container = {"name": "wrong", "image": "nix:0/nix/store/unavailable"}
pod = {"metadata": {"name": "wrong"}, "spec": {"containers": [container]}}
assert api(path, "POST", pod, 201)["status"]["reason"] == "ImageUnavailable"
api(path + "/wrong", "DELETE")
container["command"] = ["/bin/false"]
api(path, "POST", pod, 422)
assert "Hello, world!" in Path(os.environ["K8S_IR_LOG"]).read_text()
