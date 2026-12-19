import time
from fixture import api, path, pause

api(path, "POST", {"metadata": {"name": "pause", "labels": {"app": "pause"}}, "spec": {"containers": [
    {"name": "pause", "image": pause, "securityContext": {"runAsUser": 1000}},
]}}, 201)
deadline = time.monotonic() + 4
while time.monotonic() < deadline:
    state = api(path + "/pause")["status"]
    if state["phase"] != "Pending":
        break
    time.sleep(.025)
assert state["phase"] == "Running", (state, api(path + "/pause/log"))
services = "/api/v1/namespaces/default/services"
slices = "/apis/discovery.k8s.io/v1/namespaces/default/endpointslices?labelSelector=kubernetes.io%2Fservice-name%3Dtest"
api(services, "POST", {"metadata": {"name": "test"}, "spec": {"selector": {"app": "pause"},
    "ports": [{"port": 8080, "targetPort": 9090}]}}, 201)
endpoint_slice, = api(slices)["items"]
assert endpoint_slice["ports"][0]["port"] == 9090
endpoint, = endpoint_slice["endpoints"]
assert endpoint["addresses"] == [state["podIP"]]
assert endpoint["targetRef"]["name"] == "pause" and endpoint["conditions"]["ready"]
api(path + "/pause", "DELETE")
empty, = api(slices)["items"]
assert empty["endpoints"] == [] and empty["metadata"]["uid"] == endpoint_slice["metadata"]["uid"]
api(services + "/test", "DELETE")
assert not api(slices)["items"]
