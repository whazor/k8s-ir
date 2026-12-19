"""Run a single foreground operation and require a successful Pod exit."""
import json
import os
from pathlib import Path
import shlex
import sys
import time
from urllib.request import Request, urlopen


def request(path, body=None):
    url = os.environ["K8S_IR_URL"] + "/api/v1/namespaces/default/" + path
    data = json.dumps(body).encode() if body else None
    with urlopen(Request(url, data, {"Content-Type": "application/json"}), timeout=5) as response:
        return response.read()


def run(image, mounts, script=None, uid=0, timeout=120, command=None, data=()):
    if data:
        if len({Path(f).name for f in data}) != len(data):
            raise ValueError("Duplicate input filename")
        # Small text fixtures travel with the Pod command, outside persistent claims.
        lines = ["mkdir -p /tmp/inputs"]
        for path in map(Path, data):
            lines.append("printf '%s' " + shlex.quote(path.read_text().replace("$", "$$")) + " > " +
                         shlex.quote("/tmp/inputs/" + path.name))
        lines.append(script if script is not None else "exec " + shlex.join(command))
        script = "\n".join(lines)
    if script is not None:
        command = ["/bin/sh", "-eu", "-c", script]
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
                 "command": command, "volumeMounts": targets}
    request("pods", {"apiVersion": "v1", "kind": "Pod", "metadata": {"name": "operation"},
                     "spec": {"restartPolicy": "Never", "volumes": volumes, "containers": [container]}})
    deadline = time.monotonic() + timeout
    while True:
        status = json.loads(request("pods/operation"))["status"]
        if status["phase"] in ("Succeeded", "Failed") or time.monotonic() >= deadline:
            log = request("pods/operation/log").decode(errors="replace")
            print(log)
            if status["phase"] != "Succeeded":
                raise RuntimeError(status)
            return log
        time.sleep(0.1)


if __name__ == "__main__":
    options = json.loads(sys.argv[1] if len(sys.argv) > 1 else os.environ["K8S_IR_CHECK"])
    src = options.pop("src")
    run(script=Path(src).read_text() if src else None, **options)
