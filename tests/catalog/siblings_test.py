import time
from fixture import api, busybox, catalog, path, store

lower = store / catalog[busybox]["digest"].split(":")[1]

def container(name, script):
    return {"name": name, "image": busybox, "command": ["sh", "-ec", script],
            "volumeMounts": [{"name": "shared", "mountPath": "/mnt/shared"}]}

writer = container("writer", """
    readlink /proc/self/ns/net
    echo private > /private-file
    echo message > /mnt/shared/message
""")
reader = container("reader", """
    readlink /proc/self/ns/net
    for i in $(seq 1 50); do
        if test -s /mnt/shared/message; then break; fi
        sleep 0.05
    done
    test ! -e /private-file
    cat /mnt/shared/message
    id -u
""")
reader["securityContext"] = {"runAsUser": 65534, "readOnlyRootFilesystem": True}
pod = {"metadata": {"name": "siblings"}, "spec": {"restartPolicy": "Never",
       "containers": [writer, reader], "volumes": [{"name": "shared", "emptyDir": {}}]}}
for _ in range(3):
    api(path, "POST", pod, 201)
    item = path + "/siblings"
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        state = api(item)["status"]
        if state["phase"] in ("Failed", "Succeeded"):
            break
        time.sleep(0.025)
    logs = [api(item + "/log?container=" + name).splitlines() for name in ("writer", "reader")]
    assert state["phase"] == "Succeeded", (state, logs)
    assert len(logs[0]) == 1 and logs[0][0].startswith(b"net:["), logs
    assert logs[1] == logs[0] + [b"message", b"65534"], logs
    assert not (lower / "private-file").exists() and not (lower / "mnt/shared").exists()
    api(item + "/log?container=unknown", expected=404)
    api(item, "PATCH", {"spec": {"containers": [writer]}}, 422)
    patched = api(item, "PATCH", {"metadata": {"labels": {"result": "complete"}}, "status": {"phase": "Failed"}})
    assert patched["status"] == state
    api(item, "DELETE")
    assert not list(store.glob("vol-*"))
