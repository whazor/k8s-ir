"""Exercise the same client operations on fresh, isolated control planes."""
import base64
from http.client import HTTPSConnection
import json
import os
from pathlib import Path
import resource
import ssl
import subprocess
import sys
import time
from urllib.parse import urlsplit


def api_cpu(pid, config, key):
    """Compare equal amounts of verified API work over a warm TLS connection."""
    cluster = config["clusters"][0]["cluster"]
    user = config["users"][0]["user"]
    url = urlsplit(cluster["server"])
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    if "certificate-authority-data" in cluster:
        context.load_verify_locations(cadata=base64.b64decode(cluster["certificate-authority-data"]).decode())
    else:
        context.load_verify_locations(cafile=cluster["certificate-authority"])
    headers = {"Accept": "application/json"}
    if "token" in user:
        headers["Authorization"] = "Bearer " + user["token"]
    else:
        for field in ("client-certificate", "client-key"):
            path = Path(field)
            path.touch(mode=0o600)
            path.write_bytes(base64.b64decode(user[field + "-data"]))
        context.load_cert_chain("client-certificate", "client-key")

    conn = HTTPSConnection(url.hostname, url.port, context=context, timeout=5)

    def request(method, value):
        body = None
        if method == "PATCH":
            body = json.dumps({"data": {"message": value}})
            headers["Content-Type"] = "application/merge-patch+json"
        conn.request(method, key, body, headers)
        response = conn.getresponse()
        data = response.read()
        assert response.status == 200, (response.status, data[:256])
        assert json.loads(data)["data"]["message"] == value

    try:
        request("GET", "initial")
        connection = conn.sock
        results = {}
        for method, count in (("GET", 2000), ("PATCH", 500)):
            before = snapshot(pid)["cpu_ms"]
            start = time.monotonic()
            for i in range(count):
                request(method, str(i) if method == "PATCH" else "initial")
            elapsed = time.monotonic() - start
            cpu = snapshot(pid)["cpu_ms"] - before
            assert connection is not None and conn.sock is connection, "expected HTTP keep-alive"
            results[method] = {"requests": count, "cpu_ms": round(cpu, 2),
                               "wall_ms": round(1000 * elapsed, 2)}
        return results
    finally:
        conn.close()


def snapshot(pid):
    """Measure live control-plane processes between kubectl invocations."""
    # Bubblewrap gives this comparison a private PID namespace. Include any
    # workers launched by the server, excluding the client and the harness.
    processes = {}
    for path in Path("/proc").glob("[0-9]*/stat"):
        try:
            fields = path.read_text().rsplit(")", 1)[1].split()
        except (FileNotFoundError, ProcessLookupError):
            continue
        # Field 3 is state, 4 is PPID, 14-17 are user + system ticks
        # for the process and children it has already waited for.
        processes[int(path.parent.name)] = (int(fields[1]), sum(map(int, fields[11:15])))
    tree = {pid}
    frontier = tree
    while frontier:
        frontier = {child for child, (ppid, _) in processes.items() if ppid in frontier}
        tree.update(frontier)
    rss = pss = ticks = 0
    for child in tree:
        ticks += processes[child][1]
        try:
            lines = Path(f"/proc/{child}/smaps_rollup").read_text().splitlines()
        except (FileNotFoundError, ProcessLookupError):
            continue
        for line in lines:
            if line.startswith("Rss:"):
                rss += int(line.split()[1])
            elif line.startswith("Pss:"):
                pss += int(line.split()[1])
    return {"processes": len(tree), "rss_kib": rss, "pss_kib": pss,
            "cpu_ms": round(ticks * 1000 / os.sysconf("SC_CLK_TCK"), 2)}


def child_cpu():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def compare(name):
    config = Path(f"/tmp/{name}.yaml")
    env = dict(os.environ, KUBECONFIG=str(config))
    start = time.monotonic()
    if name == "ir":
        subprocess.run([sys.argv[1], "req", "-x509", "-newkey", "ed25519", "-noenc",
                        "-keyout", "key", "-out", "cert", "-subj", "/CN=localhost",
                        "-addext", "subjectAltName=IP:127.0.0.1"], check=True)
        env.update(K8S_IR_CERT="/tmp/cert", K8S_IR_KEY="/tmp/key", K8S_IR_DB="/tmp/ir.db",
                   K8S_IR_TOKENS=json.dumps({"local-test": "system:admin"}))
        config.write_text(json.dumps({
            "kind": "Config", "apiVersion": "v1", "current-context": "local",
            "clusters": [{"name": "local", "cluster": {
                "server": "https://127.0.0.1:9443", "certificate-authority": "/tmp/cert"}}],
            "contexts": [{"name": "local", "context": {"cluster": "local", "user": "local"}}],
            "users": [{"name": "local", "user": {"token": "local-test"}}]}))
        command = ["/ir", "9443"]
    else:
        command = ["/k3s", "server", "--disable-agent", "--bind-address=127.0.0.1",
                   "--advertise-address=127.0.0.1", "--node-ip=127.0.0.1", "--data-dir=/tmp/data",
                   "--write-kubeconfig=" + str(config),
                   "--disable=traefik,servicelb,coredns,metrics-server,local-storage"]

    def cli(*args, body=None):
        return subprocess.run(["/kubectl", "--request-timeout=3s", *args],
                              input=body, text=True, env=env, capture_output=True, timeout=6)

    def checked(*args, body=None):
        result = cli(*args, body=body)
        assert not result.returncode, result.stderr
        return result.stdout

    log = Path(name + ".log")
    with log.open("w") as output:
        server = subprocess.Popen(command, env=env, stdout=output, stderr=output)
    try:
        while time.monotonic() - start < 60 and server.poll() is None:
            if config.exists() and cli("get", "--raw=/readyz").stdout.strip() == "ok":
                break
            time.sleep(.01)
        else:
            raise RuntimeError(log.read_text()[-2000:])
        ready = time.monotonic() - start
        at_ready = snapshot(server.pid)
        version = json.loads(checked("get", "--raw=/version"))["gitVersion"]
        resources = sorted(checked("api-resources", "-o", "name").splitlines())
        cm = {"apiVersion": "v1", "kind": "ConfigMap", "metadata": {"name": "compare"},
              "data": {"message": "initial"}}
        checked("create", "--validate=false", "-f", "-", body=json.dumps(cm))
        key = "/api/v1/namespaces/default/configmaps/compare"
        assert json.loads(checked("get", "--raw=" + key))["data"] == cm["data"]
        checked("patch", "configmap", "compare", "--type=merge", "-p", '{"data":{"message":"changed"}}')
        assert json.loads(checked("get", "--raw=" + key))["data"]["message"] == "changed"
        checked("delete", "--raw=" + key)
        deleted = cli("get", "--raw=" + key)
        assert deleted.returncode and "NotFound" in deleted.stderr, deleted.stderr
        assert server.poll() is None
        after_crud = snapshot(server.pid)
        # Let initial controller reconciliation settle before measuring the
        # interval without client traffic. Periodic controller work still counts.
        time.sleep(5)
        before = snapshot(server.pid)
        idle_start = time.monotonic()
        time.sleep(10)
        assert server.poll() is None
        idle = snapshot(server.pid)
        idle_seconds = time.monotonic() - idle_start
        checked("create", "--validate=false", "-f", "-", body=json.dumps(cm))
        client = json.loads(checked("config", "view", "--raw", "-o", "json"))
        batches = api_cpu(server.pid, client, key)
        checked("delete", "--raw=" + key)
        # Only server files on the private tmpfs, including K3s extraction.
        if name == "k3s":
            state = Path("/tmp/data")
            blocks = sum(p.lstat().st_blocks for p in state.rglob("*"))
            database = sum(p.lstat().st_blocks for p in (state / "server/db").rglob("*"))
        else:
            database = blocks = sum(p.lstat().st_blocks for p in Path("/tmp").glob("ir.db*"))
        result = {
            "version": version, "ready_ms": round(ready * 1000, 2), "resources": resources,
            "at_ready": at_ready, "after_crud": after_crud, "idle": idle,
            "idle_seconds": round(idle_seconds, 3),
            "idle_cpu_ms": round(idle["cpu_ms"] - before["cpu_ms"], 2),
            "api_batches": batches,
            "state_kib": blocks // 2, "database_kib": database // 2,
        }
    except Exception:
        print(f"{name} process status {server.poll()}", log.read_text()[-1500:], file=sys.stderr)
        raise
    finally:
        # wait() accounts for the complete server lifetime here. All client
        # subprocesses and the certificate generator have already been reaped.
        client_cpu = child_cpu()
        if server.poll() is None:
            server.terminate()
        try:
            server.wait(timeout=5)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait()
    result["lifetime_cpu_ms"] = round((child_cpu() - client_cpu) * 1000, 2)
    return result


native = compare("ir")
reference = compare("k3s")
missing = sorted(set(reference["resources"]) - set(native["resources"]))
print(json.dumps({"native": native, "reference": reference, "missing": missing}, indent=2))
