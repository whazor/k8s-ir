"""Reproduce a sudo launch against a runner-owned catalog in the disposable VM."""
import http.client
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

from cluster import running_server
from prepare import write_catalog

server, busybox, _ = sys.argv[1:]
store = Path("/tmp/images")
store.mkdir(mode=0o700)
ref = "local/busybox:test"
write_catalog(store, {ref: ("abc", {"Cmd": ["/bin/busybox", "sleep", "60"]})}, snapshot=False)
for directory in ("bin", "etc", "proc", "dev", "tmp"):
    (store / "abc" / directory).mkdir(parents=True)
shutil.copy(busybox, store / "abc/bin/busybox")

env = dict(os.environ, K8S_IR_NETWORK="rootless", K8S_IR_IMAGES=str(store))
os.chown(store, 1000, 1000)
result = subprocess.run([server], env=env, capture_output=True, timeout=15)
assert result.returncode == 1 and not result.stdout and b"same user" in result.stderr, result

os.chown(store, 0, 0)
with running_server(server, env) as (_, url):
    client = http.client.HTTPConnection(url.split("//")[1], timeout=15)
    labels = {"app": "ci"}
    pod = {"metadata": {"labels": labels}, "spec": {"containers": [{"name": "test", "image": ref}]}}
    deployment = {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "ci"},
                  "spec": {"selector": {"matchLabels": labels}, "template": pod}}
    path = "/apis/apps/v1/namespaces/default/deployments"
    client.request("POST", path, json.dumps(deployment))
    response = client.getresponse()
    body = response.read()
    assert response.status == 201, body
    for _ in range(100):
        client.request("GET", "/api/v1/namespaces/default/pods")
        pods = json.load(client.getresponse())["items"]
        if len(pods) == 1 and pods[0]["status"].get("containerStatuses", [{}])[0].get("ready"):
            break
        time.sleep(.1)
    else:
        raise AssertionError(pods)
