"""Reconcile a real CloudNativePG Cluster and execute SQL on its primary."""
import base64
from functools import partial
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import time

from client import Client


def enter_network():
    # The controller polls the instance manager over the private Pod network.
    (Path(os.environ["K8S_IR_CGROUP"]) / "cgroup.procs").write_text("0")
    with open(f"/proc/{os.environ['K8S_IR_PID']}/ns/net", "rb") as ns:
        os.setns(ns.fileno(), 0)


config = json.loads(Path(os.environ["KUBECONFIG"]).read_text())
api = partial(Client(), token=config["users"][0]["user"]["token"])
config["clusters"][0]["cluster"]["server"] = "https://10.43.0.1"
Path("/tmp/operator.conf").write_text(json.dumps(config))
# External webhook certificate and the operator's architecture lookup path.
subprocess.run([sys.argv[1], "req", "-x509", "-noenc", "-newkey", "ec",
                "-pkeyopt", "ec_paramgen_curve:prime256v1", "-subj", "/CN=localhost",
                "-addext", "subjectAltName=IP:127.0.0.1", "-days", "1",
                "-keyout", "/tmp/apiserver.key", "-out", "/tmp/apiserver.crt"], check=True)
os.symlink("/data", "/operator")
env = dict(os.environ, KUBECONFIG="/tmp/operator.conf", WEBHOOK_CERT_DIR="/tmp",
           OPERATOR_NAMESPACE="cnpg-system", OPERATOR_IMAGE_NAME=sys.argv[2], GOMAXPROCS="2")
ns = "/api/v1/namespaces/default/"
path = "/apis/postgresql.cnpg.io/v1/namespaces/default/clusters"
api(ns + "secrets", "POST", {
    "metadata": {"name": "app-login"}, "type": "kubernetes.io/basic-auth",
    "data": {"username": base64.b64encode(b"app").decode(),
             "password": base64.b64encode(secrets.token_hex().encode()).decode()},
}, 201)
start = time.monotonic()
cluster = api(path, "POST", {
    "apiVersion": "postgresql.cnpg.io/v1", "kind": "Cluster", "metadata": {"name": "pg"},
    "spec": {
        "instances": 1, "imageName": sys.argv[3],
        "probes": {"liveness": {"initialDelaySeconds": 30}, "readiness": {"periodSeconds": 1}},
        "storage": {"size": "1Gi", "storageClass": "k8s-ir-local"},
        "bootstrap": {"initdb": {"database": "app", "owner": "app", "secret": {"name": "app-login"}}},
    },
}, 201)
with subprocess.Popen(["/data/manager_amd64", "controller"], env=env, preexec_fn=enter_network, cwd="/") as op:
    try:
        while time.monotonic() - start < 25:
            if op.poll() is not None:
                raise RuntimeError(f"controller exited with {op.returncode}")
            status = api(path + "/pg").get("status", {})
            if status.get("readyInstances") == 1 and status.get("currentPrimary") == "pg-1":
                break
            time.sleep(.1)
        else:
            subprocess.run([os.environ["KUBECTL"], "logs", "pg-1", "-c", "postgres", "--tail=20"])
            raise TimeoutError(status)

        pod = api(ns + "pods/pg-1")
        assert any(owner["uid"] == cluster["metadata"]["uid"] for owner in pod["metadata"]["ownerReferences"])
        assert api(ns + "persistentvolumeclaims/pg-1")["status"]["phase"] == "Bound"
        assert api(ns + "services/pg-rw")["spec"]["ports"][0]["port"] == 5432
        sql = "CREATE TEMP TABLE sample(n int); INSERT INTO sample VALUES (42); SELECT current_database(),n FROM sample"
        result = subprocess.check_output([os.environ["KUBECTL"], "exec", "pg-1", "-c", "postgres", "--",
                                          "psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-d", "app", "-c", sql],
                                         text=True, timeout=5)
        assert result.strip() == "app|42", result
        print(f"CNPG Cluster to verified SQL {(time.monotonic()-start)*1000:.1f} ms")
        print(f"CNPG runner to verified SQL {(time.time_ns()-int(os.environ['K8S_IR_START_NS']))/1e6:.1f} ms")
    finally:
        op.terminate()
        try:
            op.wait(2)
        except subprocess.TimeoutExpired:
            op.kill()
