"""Run a single foreground operation and require a successful Pod exit."""
import json
import os
import sys
import time
from urllib.request import Request, urlopen


def request(path, body=None):
    url = os.environ["K8S_IR_URL"] + "/api/v1/namespaces/default/" + path
    data = json.dumps(body).encode() if body else None
    with urlopen(Request(url, data, {"Content-Type": "application/json"}), timeout=5) as response:
        return response.read()


def run(image, mounts, script, uid=0, timeout=120):
    volumes, targets = [], []
    for name, path in mounts.items():
        request("persistentvolumeclaims", {
            "apiVersion": "v1", "kind": "PersistentVolumeClaim", "metadata": {"name": name},
            "spec": {"storageClassName": "k8s-ir-local", "accessModes": ["ReadWriteOnce"],
                     "resources": {"requests": {"storage": "1Gi"}}},
        })
        volumes.append({"name": name, "persistentVolumeClaim": {"claimName": name}})
        targets.append({"name": name, "mountPath": path})
    container = {"name": "operation", "image": image, "securityContext": {"runAsUser": uid, "runAsGroup": uid},
                 "command": ["/bin/sh", "-eu", "-c", script], "volumeMounts": targets}
    request("pods", {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "operation"},
                     "spec": {"restartPolicy": "Never", "volumes": volumes, "containers": [container]}})
    deadline = time.monotonic() + timeout
    while True:
        status = json.loads(request("pods/operation"))["status"]
        if status["phase"] in ("Succeeded", "Failed") or time.monotonic() >= deadline:
            print(request("pods/operation/log").decode(errors="replace"))
            if status["phase"] != "Succeeded":
                raise RuntimeError(status)
            return
        time.sleep(0.1)


if __name__ == "__main__":
    options = json.loads(sys.argv[1] if len(sys.argv) > 1 else os.environ["K8S_IR_CHECK"])
    with open(options.pop("src")) as source:
        run(script=source.read(), **options)
