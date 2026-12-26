"""Run one capture, branch or test in a disposable rootless OCI container."""
from contextlib import ExitStack
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tarfile
import tempfile
import time
from urllib.request import urlopen


def resources(stack, bundle, root, bind, plan):
    """Translate Bazel runfiles into stable paths in this branch's container."""
    from volume import layer_cache, mount_claims

    store = bundle / "store"
    store.mkdir()
    runtime = root / "runtime"
    runtime.mkdir()
    # The launcher exposes just this service's cgroup namespace.
    bind("/sys/fs/cgroup", "/sys/fs/cgroup")
    for path in ("/sys/fs/cgroup/cgroup.procs", "/sys/fs/cgroup/pods/cgroup.procs"):
        bind(path, path, writable=True)
    bind("/sys/fs/bpf", "/sys/fs/bpf")
    (runtime / "scratch").mkdir()
    catalog = {}
    seen = set()
    for ref, path in plan["images"].items():
        source = Path(path).resolve()
        image = json.loads(source.read_text())[ref]
        digest = image["digest"].removeprefix("sha256:")
        if digest not in seen:
            bind(source.parent / digest, "/runtime/" + digest)
            seen.add(digest)
        spec = image["spec"]
        spec["root"]["path"] = "/runtime/scratch/root"
        for mount in spec["mounts"]:
            if mount["type"] == "bind":
                mount["source"] = "/runtime/" + mount["source"]
        (runtime / "resolv.conf").write_bytes((source.parent / "resolv.conf").read_bytes())
        catalog[ref] = image
    if plan["volumes"]:
        cache = layer_cache()
        start = time.monotonic()
        sources = mount_claims(stack, store, plan["volumes"], cache, cow=os.environ.get("K8S_IR_COW"),
                               report_sizes=os.environ.get("K8S_IR_VOLUME_STATS") == "1")
        print(f"PVC mounts {(time.monotonic()-start)*1000:.1f} ms, cache={bool(cache)}", flush=True)
        claims = {}
        for claim, path in sources.items():
            dest = "/runtime/" + Path(path).name
            bind(path, dest, writable=True)
            claims[claim] = dest
        catalog["@claims"] = claims
    (runtime / "catalog.json").write_text(json.dumps(catalog))


def container(server, kubectl, script, parent, output, *data):
    start = time.time_ns()
    split = data.index("--")
    data, args = data[:split], data[split + 1:]
    if len({Path(path).name for path in data}) != len(data):
        sys.exit("Checkpoint data files must have unique basenames under /data")
    with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
        bundle = Path(tmp).resolve()
        root = bundle / "rootfs"
        root.mkdir()
        if parent != "-":
            with tarfile.open(parent) as archive:
                archive.extractall(root, filter="data")
        else:
            (root / "state").mkdir()

        mounts = [
            {"destination": "/proc", "type": "proc", "source": "proc"},
            {"destination": "/dev", "type": "tmpfs", "source": "tmpfs"},
            {"destination": "/tmp", "type": "tmpfs", "source": "tmpfs"},
        ]

        def bind(src, dest, writable=False):
            mounts.append({"destination": dest, "type": "bind", "source": str(Path(src).resolve()),
                           "options": ["bind", "rw" if writable else "ro", "nosuid", "nodev"]})

        bind("/nix/store", "/nix/store")
        bind(server, "/server")
        bind(kubectl, "/kubectl")
        bind(__file__, "/memory.py")
        bind(script, "/step" + Path(script).suffix)
        for path in data:
            bind(path, "/data/" + Path(path).name)
        delegated = False
        if branch := os.environ.get("K8S_IR_BRANCH"):
            plan = json.loads(Path(branch).read_text())
            if plan["images"]:
                # Stay in the token owner namespace. Never grant these capabilities
                # in the initial user namespace or bind the host cgroup tree.
                mapping = Path("/proc/self/uid_map").read_text().split()
                if not (os.getuid() == 0 and len(mapping) == 3 and mapping[0] == "0"
                        and int(mapping[1]) > 0 and mapping[2] == "1"
                        and os.environ.get("LIBBPF_BPF_TOKEN_PATH") == "/sys/fs/bpf"
                        and os.environ.get("K8S_IR_CGROUP") == "/sys/fs/cgroup/pods"
                        and Path("/proc/self/cgroup").read_text().strip() == "0::/"):
                    sys.exit("Image restores require the dev/bpf-token/run launcher")
                delegated = True
                resources(stack, bundle, root, bind, plan)

        credentials = []
        if "K8S_IR_USERS" in os.environ:
            if not (root / "runtime/catalog.json").exists():
                sys.exit("In-cluster authentication requires an image branch")
            bind(Path(__file__).with_name("cluster.py"), "/data/cluster.py")
            credentials = [key + "=" + os.environ[key] for key in ("K8S_IR_USERS", "K8S_IR_OPENSSL")]

        # CRIU saves the bounding set at capture. The restored server must
        # create Pod namespaces, attach the hooks and bind cluster DNS.
        # OverlayFS also needs DAC_OVERRIDE in the private user namespace
        # to use its work directory on the launcher's fresh tmpfs.
        caps = ["CAP_CHECKPOINT_RESTORE", "CAP_SYS_PTRACE", "CAP_NET_ADMIN", "CAP_NET_BIND_SERVICE",
                "CAP_SETPCAP", "CAP_SETFCAP", "CAP_SYS_ADMIN", "CAP_BPF", "CAP_PERFMON", "CAP_DAC_OVERRIDE"]
        if delegated:
            credentials.append("K8S_IR_CGROUP=/sys/fs/cgroup/pods")
        config = {
            "ociVersion": "1.0.2",
            "root": {"path": "rootfs"},
            "process": {
                "user": {"uid": 0, "gid": 0},
                "args": [sys.executable, "-B", "/memory.py", "--inside",
                         "/step" + Path(script).suffix, "test" if output == "-" else "capture", *args],
                "env": credentials + ["PATH=" + os.environ["PATH"], "HOME=/tmp", "TEST_TMPDIR=/tmp",
                        "K8S_IR_START_NS=" + str(start),
                        "PYTHONPATH=/data", "KUBECTL=/kubectl", "KUBECONFIG=/tmp/config"],
                "cwd": "/state",
                "capabilities": {key: caps for key in ("bounding", "effective", "permitted")},
            },
            "mounts": mounts,
            "linux": {
                "namespaces": [{"type": ns} for ns in ("pid", "network", "ipc", "uts", "mount", "user")],
                "uidMappings": [{"containerID": 0, "hostID": os.getuid(), "size": 1}],
                "gidMappings": [{"containerID": 0, "hostID": os.getgid(), "size": 1}],
            },
        }
        if delegated:
            config["linux"]["namespaces"].remove({"type": "user"})
            del config["linux"]["uidMappings"], config["linux"]["gidMappings"]
        (bundle / "config.json").write_text(json.dumps(config))
        result = subprocess.run(["crun", "--root", str(bundle / "run"), "--cgroup-manager=disabled",
                                 "run", "fixture"], cwd=bundle)
        if result.returncode:
            sys.exit(f"Container step {script} failed (exit {result.returncode})")
        if output != "-":
            with tarfile.open(output, "w:gz", compresslevel=1) as archive:
                for name in ("images", "state"):
                    archive.add(root / name, arcname=name)


def criu(action, *args):
    log = Path("/tmp") / (action + ".log")
    result = subprocess.run(["criu", action, "--unprivileged", "--shell-job", "--no-default-config",
                             "-D", "/images", "-o", str(log), *args])
    if result.returncode:
        if log.exists():
            print(log.read_text(), file=sys.stderr)
        sys.exit(f"CRIU {action} failed (exit {result.returncode})")


def wait_until(pid, check):
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        status = Path(f"/proc/{pid}/status").read_text().split("State:", 1)[1].split()[0]
        if status == "Z":
            raise RuntimeError("server exited: " + Path("/state/server.log").read_text())
        if check(status):
            return
        time.sleep(.01)
    raise TimeoutError(f"server {pid} did not reach expected state, last state {status}")


def inside(script, mode, *args):
    subprocess.run(["ip", "link", "set", "lo", "up"], check=True)
    url = "http://127.0.0.1:18891"
    if "K8S_IR_USERS" in os.environ:
        url = url.replace("http:", "https:")
    config = {
        "apiVersion": "v1", "kind": "Config", "current-context": "ir",
        "clusters": [{"name": "ir", "cluster": {"server": url}}],
        "contexts": [{"name": "ir", "context": {"cluster": "ir"}}],
    }
    context = None
    images = Path("/images")
    if images.exists():
        criu("restore", "-d", "--pidfile", "/tmp/pid")
        pid = int(Path("/tmp/pid").read_text())
        if "K8S_IR_USERS" in os.environ:
            from cluster import configure_tls
            settings = dict(os.environ)
            context = configure_tls(Path("/tmp"), settings, config)
            Path("/tmp/tokens.json").write_text(settings["K8S_IR_TOKENS"])
        os.kill(pid, signal.SIGCONT)
    else:
        # Keep the saved PID clear of CRIU's own restore process.
        subprocess.run(["true"], check=True)
        proc = subprocess.Popen(["/server", "18891"], start_new_session=True,
                                env={"K8S_IR_CHECKPOINT": "1", "PATH": os.environ["PATH"],
                                     "K8S_IR_CGROUP": "/sys/fs/cgroup/pods",
                                     "LIBBPF_BPF_TOKEN_PATH": "/sys/fs/bpf"},
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=open("/state/server.log", "ab"))
        pid = proc.pid

    def ready(_):
        try:
            with urlopen(url + "/readyz", timeout=1, context=context) as response:
                return response.read() == b"ok"
        except OSError:
            return False

    wait_until(pid, ready)
    if mode == "test":
        print(f"API ready {(time.time_ns()-int(os.environ['K8S_IR_START_NS']))/1e6:.1f} ms", flush=True)
    Path("/tmp/config").write_text(json.dumps(config))
    command = [sys.executable, "-B"] if script.endswith(".py") else ["bash", "-eu"]
    env = dict(os.environ, K8S_IR_URL=url, K8S_IR_PID=str(pid))
    result = subprocess.run(command + [script, *args], env=env)
    if result.returncode:
        sys.exit(result.returncode)
    if mode == "capture":
        os.kill(pid, signal.SIGUSR1)
        wait_until(pid, lambda state: state == "T")
        if any(os.readlink(fd).startswith("socket:") for fd in Path(f"/proc/{pid}/fd").iterdir()):
            sys.exit("Server has open sockets at checkpoint. Close clients and watches before setup exits.")
        if images.exists():
            images.rename("/previous")
        images.mkdir()
        criu("dump", "-t", str(pid))


if __name__ == "__main__":
    if sys.argv[1] == "--inside":
        inside(*sys.argv[2:])
    else:
        container(*sys.argv[1:])
