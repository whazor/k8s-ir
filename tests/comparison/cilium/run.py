"""Run the same Pod-to-Service experiment in each disposable guest."""
import contextlib
import json
import os
import select
import subprocess
import sys
import time
from pathlib import Path
from urllib.request import Request, urlopen

from cluster import running_server

mode = sys.argv[1]
ir = mode == "ir"
core = "/api/v1/namespaces/default/"
policies = "/apis/cilium.io/v2/namespaces/default/ciliumnetworkpolicies"
exchange = Path("/exchange")


def api(path, body=None, method="GET"):
    data = json.dumps(body).encode() if body else None
    if ir:
        with urlopen(Request(url + path, data=data, method=method), timeout=5) as response:
            return json.load(response)
    cmd = ["kubectl", {"POST": "create", "GET": "get", "PUT": "replace"}[method], "--raw", path]
    if body:
        cmd.extend(["-f", "-"])
    return json.loads(subprocess.check_output(cmd, input=data, timeout=15))


def bundle(role, directory=exchange):
    root = Path("/tmp/rootfs")
    for d in ["dev", "proc", "exchange"]:
        (root / d).mkdir(parents=True, exist_ok=True)
    (root / "probe").touch()
    spec = {
        "ociVersion": "1.1.0",
        "root": {"path": "rootfs", "readonly": True},
        "process": {"args": ["/probe", role], "user": {"uid": 0, "gid": 0}, "noNewPrivileges": True, "cwd": "/"},
        "mounts": [
            {"type": "bind", "source": "/probe", "destination": "/probe", "options": ["bind", "ro"]},
            {"type": "bind", "source": str(directory), "destination": "/exchange", "options": ["bind", "rw"]},
            {"type": "proc", "source": "proc", "destination": "/proc"},
        ],
        "linux": {
            "namespaces": [{"type": t} for t in ("user", "pid", "mount", "ipc", "uts")],
            "uidMappings": [{"hostID": 0, "containerID": 0, "size": 1}],
            "gidMappings": [{"hostID": 0, "containerID": 0, "size": 1}],
        },
    }
    Path("/tmp/network.json").write_text(json.dumps(spec))
    Path("/tmp/image").write_text("nix:0/bench")


def pod(role, directory=exchange):
    container = {"name": role, "image": "nix:0/bench"}
    spec = {"containers": [container], "automountServiceAccountToken": False}
    if ir:
        bundle(role, directory)
    else:
        container.update(image="registry.k8s.io/pause:3.10.1", command=["/probe", role], imagePullPolicy="Never")
        container["volumeMounts"] = [
            {"name": part, "mountPath": "/" + part, "readOnly": part == "probe"} for part in ["probe", "exchange"]
        ]
        spec["volumes"] = [{"name": "probe", "hostPath": {"path": "/probe"}},
                           {"name": "exchange", "hostPath": {"path": str(directory)}}]
    api(core + "pods", {
        "apiVersion": "v1", "kind": "Pod", "metadata": {"name": role, "labels": {"app": role.split("-")[0]}}, "spec": spec,
    }, "POST")
    for _ in range(90):
        status = api(core + "pods/" + role)["status"]
        # The fixed-bundle launcher publishes the Pod IP before exec. Wait
        # for the matching executable before changing the next bundle.
        started = status.get("phase") == "Running"
        if ir:
            for path in Path("/proc").glob("[0-9]*/cmdline"):
                with contextlib.suppress(FileNotFoundError, ProcessLookupError):
                    if path.read_bytes() == f"/probe\0{role}\0".encode():
                        started = True
                        break
        if started and status.get("podIP"):
            return status["podIP"]
        time.sleep(0.35)
    raise RuntimeError(status)


def policy(phase):
    ports = {"ports": [{"port": "8080", "protocol": "TCP"}]}
    if phase == "http":
        ports["rules"] = {"http": [{"method": "GET", "path": "^/public$"}]}
    obj = {
        "apiVersion": "cilium.io/v2", "kind": "CiliumNetworkPolicy", "metadata": {"name": "access"},
        "spec": {
            "endpointSelector": {"matchLabels": {"app": "echo"}},
            "ingress": [{"fromEndpoints": [{"matchLabels": {"app": "client"}}], "toPorts": [ports]}],
        },
    }
    if phase == "l4":
        api(policies, obj, "POST")
    else:
        path = policies + "/access"
        obj["metadata"]["resourceVersion"] = api(path)["metadata"]["resourceVersion"]
        api(path, obj, "PUT")


def snapshot(memory=False):
    # Guest CPU includes softirqs and work billed to the connecting Pod.
    cpu = list(map(int, Path("/proc/stat").read_text().splitlines()[0].split()[1:]))
    ticks = {"guest": sum(cpu[:3] + cpu[5:8])}
    pss = {}
    for folder in Path("/proc").glob("[0-9]*"):
        try:
            name = Path(os.readlink(folder / "exe")).name
            if name in ("server", "probe"):
                group = name
            elif name.startswith(("cilium", "envoy", "hubble")):
                group = "cilium"
            elif name.startswith(("k3s", "containerd", "crun")):
                group = "runtime"
            else:
                continue
            stat = (folder / "stat").read_text().rsplit(")", 1)[1].split()
            ticks[group] = ticks.get(group, 0) + int(stat[11]) + int(stat[12])
            if memory:
                size = int((folder / "smaps_rollup").read_text().split("\nPss:")[1].split()[0])
                pss[group] = pss.get(group, 0) + size
                print("process", name, group, size)
        except (FileNotFoundError, ProcessLookupError):
            continue
    return ticks, pss


def delta(before, after):
    return {k: (after[k] - before[k]) * 1000 / os.sysconf("SC_CLK_TCK") for k in before.keys() & after.keys()}


def guest_sample():
    # Include the kernel, BPF, container runtime, client and server on both sides.
    cpu = list(map(int, Path("/proc/stat").read_text().splitlines()[0].split()[1:]))
    memory = {}
    for line in Path("/proc/meminfo").read_text().splitlines():
        key, value = line.split(":", 1)
        if key in ("MemTotal", "MemAvailable"):
            memory[key] = int(value.split()[0])
    return {
        "time": time.monotonic(),
        "busy_ticks": sum(cpu[:3]) + cpu[5] + cpu[6],
        "steal_ticks": cpu[7],
        "used_kib": memory["MemTotal"] - memory["MemAvailable"],
    }


def measure_resources(requests, replies, svc, rps):
    seconds = 60
    samples = [guest_sample()]
    if rps:
        command = {"URL": f"http://{svc}/public", "Status": 200, "N": rps * seconds, "RPS": rps}
        os.write(requests, json.dumps(command).encode() + b"\n")

    for offset in range(5, seconds + 1, 5):
        time.sleep(max(0, samples[0]["time"] + offset - time.monotonic()))
        samples.append(guest_sample())

    result = {"rps": rps, "samples": samples, "ticks_per_second": os.sysconf("SC_CLK_TCK")}
    if rps:
        if not select.select([replies], [], [], 2)[0]:
            raise TimeoutError("paced probe did not finish")
        batch = json.loads(os.read(replies, 4096))
        if (batch.get("n") != rps * seconds or batch["timeouts"] or
                abs(batch["seconds"] - seconds) > 0.1):
            raise RuntimeError(f"missed the requested load: {batch}")
        result["batch"] = batch
    print("resource window", rps, "requests/s complete")
    return result


def new_client(phase):
    directory = exchange / phase
    directory.mkdir()
    for name in ("requests", "replies"):
        os.mkfifo(directory / name)
        if not ir:
            # The pinned pause image runs as 65535. Keep it unprivileged.
            os.chown(directory / name, 65535, 65535)
    pipes = [os.open(directory / name, os.O_RDWR) for name in ("requests", "replies")]
    return pod("client-" + phase, directory), *pipes


def run():
    echo = pod("echo")
    svc = api(core + "services", {
        "apiVersion": "v1", "kind": "Service", "metadata": {"name": "echo"},
        "spec": {"selector": {"app": "echo"}, "ports": [{"port": 80, "targetPort": 8080}]},
    }, "POST")["spec"]["clusterIP"]

    def send(path="/public", status=200, n=1, address=None):
        data = {"URL": "http://" + (address or svc + ":80") + path, "Status": status, "N": n}
        os.write(requests, json.dumps(data).encode() + b"\n")
        if not select.select([replies], [], [], 32)[0]:
            raise TimeoutError("probe did not reply")
        return json.loads(os.read(replies, 4096))

    def verify(**kwargs):
        for _ in range(60):
            result = send(**kwargs)
            if "error" not in result:
                print("verified", kwargs, result)
                return
            time.sleep(0.25)
        raise RuntimeError((kwargs, result))

    results = {"stack": mode, "phases": {}}
    for phase in ["open", "l4", "http"]:
        # A fresh source IP prevents reuse of previous phases' conntrack
        # entries when the backend transitions from direct to proxied TCP.
        client, requests, replies = new_client(phase)
        print(mode, phase, client, "->", svc, "->", echo)
        if phase != "open":
            policy(phase)
        verify()
        verify(address=echo + ":8081", status=200 if phase == "open" else 0)
        verify(path="/private", status=403 if phase == "http" else 200)
        verify()
        time.sleep(2)
        warmup = send(n=300)
        assert warmup.get("n") == 300, warmup
        print("warmup", warmup)
        if phase == "http":
            _, results["pss_kib"] = snapshot(True)
            # Let startup work settle, then compare identical wall time and load.
            time.sleep(20)
            results["resources"] = [measure_resources(requests, replies, svc, rate)
                                    for rate in (0, 100)]
        batches = []
        for _ in range(5):
            before = snapshot()[0]
            batch = send(n=2000)
            after = snapshot()[0]
            assert batch.get("n") == 2000, batch
            batch["cpu_ms"] = delta(before, after)
            print(phase, batch)
            batches.append(batch)
        results["phases"][phase] = batches
    print("RESULT", json.dumps(results, separators=(",", ":")))


if ir:
    bundle("echo")
context = running_server("/server", dict(os.environ, K8S_IR_BUNDLE="/tmp")) if ir else contextlib.nullcontext((None, None))
with context as (_, url):
    run()
