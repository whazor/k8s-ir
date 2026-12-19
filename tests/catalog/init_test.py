import time
from fixture import api, busybox, path, store

def container(name, command):
    return {"name": name, "image": busybox, "command": ["sh", "-ec", command],
            "volumeMounts": [{"name": "state", "mountPath": "/state"}]}

for fail in (False, True):
    # The second process must see the first process's write. The app
    # can only read the completed sequence if both init tasks succeeded.
    item = path + "/ordered"
    step = "exit 7" if fail else "echo second >>/state/steps"
    api(path, "POST", {"metadata": {"name": "ordered"}, "spec": {
        "restartPolicy": "Never", "volumes": [{"name": "state", "emptyDir": {}}],
        "initContainers": [container("first", "echo first | tee /state/steps"),
                           container("second", 'test "$(cat /state/steps)" = first; ' + step)],
        "containers": [container("app", "cat /state/steps")]}}, 201)
    limit = time.monotonic() + 6
    while time.monotonic() < limit:
        state = api(item)["status"]
        if state["phase"] in ("Succeeded", "Failed"):
            break
        time.sleep(.025)
    assert state["phase"] == ("Failed" if fail else "Succeeded"), state
    first, second = state["initContainerStatuses"]
    assert first["ready"] and first["state"]["terminated"]["exitCode"] == 0
    assert second["state"]["terminated"]["exitCode"] == (7 if fail else 0)
    assert api(item + "/log?container=first") == b"first\n"
    if fail:
        assert state["containerStatuses"][0]["state"]["waiting"]["reason"] == "PodInitializing"
        api(item + "/log?container=app", expected=404)
    else:
        assert api(item + "/log") == b"first\nsecond\n"
    api(item, "DELETE")
    assert not list(store.glob("vol-*"))
