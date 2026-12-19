import time
from fixture import api, busybox, path, store

item = path + "/subpath"
container = {"name": "app", "image": busybox,
             "command": ["sh", "-ec", "echo ok >/part/marker; cat /full/logs/worker/marker"],
             "env": [{"name": "SUB", "valueFrom": {"fieldRef": {
                 "fieldPath": "metadata.annotations['logs.example/path']"}}}],
             "volumeMounts": [{"name": "data", "mountPath": "/full"},
                              {"name": "data", "mountPath": "/part", "subPathExpr": "$(SUB)/worker"}]}
pod = {"metadata": {"name": "subpath"}, "spec": {"restartPolicy": "Never",
       "containers": [container], "volumes": [{"name": "data", "emptyDir": {}}]}}
created = api(path, "POST", pod, 201)
uid = created["metadata"]["uid"]

def annotate(value):
    return api(item, "PATCH", {"metadata": {"annotations": {"logs.example/path": value}}})

for pending in [created, annotate("../escape"), annotate("logs/../outside"), annotate("/tmp"),
                annotate("logs//nested"), annotate("logs\x00/other")]:
    state = pending["status"]
    assert state["phase"] == "Pending", state
    assert state["containerStatuses"][0]["state"]["waiting"]["reason"] == "CreateContainerConfigError"
assert annotate("logs")["metadata"]["uid"] == uid
limit = time.monotonic() + 5
while time.monotonic() < limit:
    state = api(item)["status"]
    if state["phase"] in ("Succeeded", "Failed"):
        break
    time.sleep(.025)
logs = api(item + "/log")
assert state["phase"] == "Succeeded" and logs == b"ok\n", (state, logs)
api(item, "DELETE")
assert not list(store.glob("vol-*"))
