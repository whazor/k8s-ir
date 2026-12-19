import time
from fixture import api, busybox

base = "/api/v1/namespaces/default"
source = base + "/configmaps/health"
pod = base + "/pods/probe"
api(base + "/configmaps", "POST", {"metadata": {"name": "health"}, "data": {}}, 201)
api(base + "/pods", "POST", {"metadata": {"name": "probe"}, "spec": {
    "volumes": [{"name": "health", "configMap": {"name": "health"}}],
    "containers": [{"name": "http", "image": busybox,
        "command": ["httpd", "-f", "-p", "8080", "-h", "/srv/health"],
        "ports": [{"containerPort": 8080, "name": "http"}],
        "readinessProbe": {"periodSeconds": 1, "failureThreshold": 1,
                           "httpGet": {"path": "/ready", "port": "http"}},
        "volumeMounts": [{"name": "health", "mountPath": "/srv/health"}]}]}}, 201)

def wait_ready(expect):
    limit = time.monotonic() + 5
    while time.monotonic() < limit:
        state = api(pod)["status"]
        if state["phase"] == "Running" and state["containerStatuses"][0]["ready"] == expect:
            condition = next(c for c in state["conditions"] if c["type"] == "Ready")
            assert condition["status"] == str(expect)
            return state["containerStatuses"][0]["containerID"]
        time.sleep(.05)
    raise AssertionError((state, api(pod + "/log")))

def wait_warning(uid, minimum):
    limit = time.monotonic() + 5
    while time.monotonic() < limit:
        warnings = [e for e in api(base + "/events")["items"]
                    if e["involvedObject"]["uid"] == uid and e["reason"] == "Unhealthy"]
        if warnings:
            event, = warnings
            if event["count"] >= minimum:
                return event
        time.sleep(.05)
    raise AssertionError(warnings)

cid = wait_ready(False)
uid = api(pod)["metadata"]["uid"]
warning = wait_warning(uid, 2)
assert warning["apiVersion"] == "v1" and warning["type"] == "Warning"
assert warning["involvedObject"]["fieldPath"] == "spec.containers{http}"
assert warning["involvedObject"]["name"] == "probe"
assert "Readiness probe failed" in warning["message"] and ":8080/ready" in warning["message"]
converted = api("/apis/events.k8s.io/v1/namespaces/default/events/" + warning["metadata"]["name"])
assert converted["regarding"]["uid"] == uid and converted["note"] == warning["message"]
api(source, "PATCH", {"data": {"ready": "ok"}})
assert wait_ready(True) == cid
api(source, "PATCH", {"data": {"ready": None}})
assert wait_ready(False) == cid
again = wait_warning(uid, warning["count"] + 1)
assert again["metadata"]["uid"] == warning["metadata"]["uid"]
assert again["firstTimestamp"] == warning["firstTimestamp"]
assert again["lastTimestamp"] > warning["lastTimestamp"]
api(pod, "DELETE")
api(source, "DELETE")
