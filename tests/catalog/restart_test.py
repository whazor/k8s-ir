import calendar
import time
from fixture import api, busybox, path

# The first attempt deliberately fails liveness. The second sees the
# marker on the same emptyDir and must pass both probes.
item = path + "/restart"
spec = {"restartPolicy": "Always", "volumes": [{"name": "state", "emptyDir": {}}],
        "containers": [{"name": "app", "image": busybox,
            "command": ["sh", "-ec", "if test -f /work/attempt; then touch /work/healthy; fi; "
                                     "touch /work/attempt; exec httpd -f -p 8088"],
            "volumeMounts": [{"name": "state", "mountPath": "/work"}],
            "ports": [{"name": "web", "containerPort": 8088}],
            "readinessProbe": {"periodSeconds": 1, "tcpSocket": {"port": "web"}},
            "livenessProbe": {"terminationGracePeriodSeconds": 1, "initialDelaySeconds": 2, "periodSeconds": 1, "failureThreshold": 1,
                              "exec": {"command": ["test", "-f", "/work/healthy"]}}}]}
services = "/api/v1/namespaces/default/services"
slices = "/apis/discovery.k8s.io/v1/namespaces/default/endpointslices?labelSelector=kubernetes.io%2Fservice-name%3Drestart"
labels = {"app": "restart"}
api(services, "POST", {"metadata": {"name": "restart"}, "spec": {
    "selector": labels, "ports": [{"port": 80, "targetPort": "web"}]}}, 201)
pod = api(path, "POST", {"metadata": {"name": "restart", "labels": labels}, "spec": spec}, 201)
first = None
saw_backoff = False
# Allow for cold filesystem setup in parallel with another image test.
# Verify the actual backoff separately from process startup latency.
deadline = time.monotonic() + 45
while time.monotonic() < deadline:
    now = api(item)
    assert now["metadata"]["uid"] == pod["metadata"]["uid"]
    state = now["status"]
    assert state["podIP"] == pod["status"]["podIP"]
    if not saw_backoff and any(c["state"].get("waiting", {}).get("reason") == "CrashLoopBackOff"
                               for c in state.get("containerStatuses", [])):
        current_slice, = api(slices)["items"]
        backend, = current_slice["endpoints"]
        assert backend["addresses"] == [state["podIP"]]
        assert not backend["conditions"]["ready"] and not backend["conditions"]["serving"]
        saw_backoff = True
    if state["phase"] == "Running":
        status = state["containerStatuses"][0]
        if status["ready"] and status["restartCount"] == 0:
            first = status["containerID"]
        if status["ready"] and status["restartCount"] == 1:
            assert saw_backoff and first and status["containerID"] != first
            recovered, = api(slices)["items"]
            assert recovered["endpoints"][0]["conditions"]["ready"]
            previous = status["lastState"]["terminated"]
            assert previous["containerID"] == first
            finished = time.strptime(previous["finishedAt"], "%Y-%m-%dT%H:%M:%SZ")
            started = time.strptime(status["state"]["running"]["startedAt"], "%Y-%m-%dT%H:%M:%SZ")
            assert calendar.timegm(started) - calendar.timegm(finished) >= 10, status
            time.sleep(2.5)
            current = api(item)["status"]["containerStatuses"][0]
            assert current["ready"] and current["restartCount"] == 1, current
            break
    time.sleep(.1)
else:
    raise AssertionError((first, state, api(item + "/log")))
api(item, "DELETE")
api(services + "/restart", "DELETE")
