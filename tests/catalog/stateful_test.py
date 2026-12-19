import time
from fixture import api, busybox, pause

sets = "/apis/apps/v1/namespaces/default/statefulsets"
pods = "/api/v1/namespaces/default/pods"
labels = {"app": "worker", "group": "batch"}
api(sets, "POST", {"metadata": {"name": "worker"}, "spec": {
    "replicas": 3, "serviceName": "worker",
    "selector": {"matchLabels": labels},
    "template": {"metadata": {"labels": labels}, "spec": {
        "containers": [{"name": "main", "image": pause}]}}}}, 201)

def wait_for(count, replaced=None):
    limit = time.monotonic() + 6
    while time.monotonic() < limit:
        state = api(sets + "/worker").get("status", {})
        found = api(pods + "?labelSelector=app%3Dworker%2Cgroup%3Dbatch")["items"]
        by_name = {p["metadata"]["name"]: p["metadata"]["uid"] for p in found}
        if (state.get("readyReplicas") == count and set(by_name) == {f"worker-{i}" for i in range(count)}
                and replaced not in by_name.values()):
            return by_name
        time.sleep(.05)
    raise AssertionError((state, by_name))

services = "/api/v1/namespaces/default/services"
api(services, "POST", {"metadata": {"name": "worker"}, "spec": {
    "clusterIP": "None", "selector": labels}}, 201)

def verify_dns(count):
    workers = [api(pods + f"/worker-{i}")["status"]["podIP"] for i in range(count)]
    endpoints = api("/api/v1/namespaces/default/endpoints/worker")
    assert {e["ip"] for e in endpoints["subsets"][0]["addresses"]} == set(workers)
    script = ("nslookup -type=a worker.default.svc.cluster.local 10.42.0.1; "
              "echo SINGLE; nslookup -type=a worker-0.worker 10.42.0.1")
    api(pods, "POST", {"metadata": {"name": "dns"}, "spec": {"restartPolicy": "Never",
        "containers": [{"name": "dns", "image": busybox, "command": ["sh", "-ec", script]}]}}, 201)
    limit = time.monotonic() + 5
    while time.monotonic() < limit:
        state = api(pods + "/dns")["status"]
        if state["phase"] in ("Succeeded", "Failed"):
            break
        time.sleep(.025)
    log = api(pods + "/dns/log").decode()
    assert state["phase"] == "Succeeded", (state, log)
    all_ips, single = log.split("SINGLE")
    assert all(ip in all_ips.split() for ip in workers), log
    assert workers[0] in single.split() and not set(workers[1:]).intersection(single.split()), log
    api(pods + "/dns", "DELETE")

original = wait_for(3)
verify_dns(3)
api(pods + "/worker-1", "DELETE")
updated = wait_for(3, original["worker-1"])
assert original["worker-0"] == updated["worker-0"] and original["worker-2"] == updated["worker-2"]
api(sets + "/worker/scale", "PATCH", {"spec": {"replicas": 1}})
assert wait_for(1) == {"worker-0": original["worker-0"]}
verify_dns(1)
api(services + "/worker", "DELETE")
api(sets + "/worker", "DELETE")
assert not api(pods)["items"]
