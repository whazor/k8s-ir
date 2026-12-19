from fixture import api, path, pause

classes = "/apis/scheduling.k8s.io/v1/priorityclasses"
api(classes, "POST", {"metadata": {"name": "urgent"}, "value": 100}, 201)
api(classes + "/urgent", "PATCH", {"value": 10}, 422)
resource = "example.org/device"
api("/api/v1/nodes/local/status", "PATCH", {"status": {
    "capacity": {resource: "2"}, "allocatable": {resource: "2"}}})

def submit(name, units, priority=""):
    return api(path, "POST", {"metadata": {"name": name}, "spec": {
        "priorityClassName": priority,
        "containers": [{"name": "app", "image": pause,
                        "resources": {"requests": {resource: str(units)}}}]}}, 201)

low = submit("low", 2)
assert low["spec"]["nodeName"] == "local"
assert "nodeName" not in submit("queued", 1)["spec"]
too_big = submit("oversized", 3, "urgent")
assert too_big["status"]["conditions"][0]["reason"] == "Unschedulable"
assert api(path + "/low")["metadata"]["uid"] == low["metadata"]["uid"]
high = submit("high", 2, "urgent")
assert high["spec"]["priority"] == 100 and high["spec"]["nodeName"] == "local"
api(path + "/low", expected=404)
api(path + "/high", "DELETE")
assert api(path + "/queued")["spec"]["nodeName"] == "local"
for name in ("queued", "oversized"):
    api(path + "/" + name, "DELETE")
api(classes + "/urgent", "DELETE")
