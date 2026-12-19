"""Exercise the real Flux path from Git to the echo Service, including failed readiness."""
import contextlib
import hashlib
import json
import os
import shutil
import socket
import subprocess
import sys
import threading
import time
from http.client import HTTPConnection
from urllib.request import urlopen
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from serve import enter_network, serve

kubectl = os.environ["KUBECTL"]
assets = Path(os.environ["CHART"]).parent.parent
flux = os.environ["FLUX"]
started = time.monotonic()
fixture = Path("tests/cluster-template/kubernetes")


def run(*args, stdin=None, cwd=None):
    return subprocess.check_output(args, input=stdin, text=True, cwd=cwd, timeout=20).strip()


class Sources(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        self.git()

    def git(self):
        path, _, query = self.path.partition("?")
        if path not in ("/repo.git/info/refs", "/repo.git/git-upload-pack"):
            return self.send_error(404)
        length = self.headers.get("Content-Length", "0")
        env = dict(os.environ, GIT_PROJECT_ROOT=str(self.server.root), GIT_HTTP_EXPORT_ALL="1",
                   PATH_INFO=path, QUERY_STRING=query, REQUEST_METHOD=self.command,
                   CONTENT_TYPE=self.headers.get("Content-Type", ""), CONTENT_LENGTH=length)
        data = subprocess.check_output(["git", "http-backend"], env=env, input=self.rfile.read(int(length)))
        head, body = data.split(b"\r\n\r\n", 1)
        self.send_response(200)
        self.send_header("Content-Type", next(s.split(": ",1)[1] for s in head.decode().splitlines() if s.startswith("Content-Type:")))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/repo.git/"):
            return self.git()
        chart = assets / "chart"
        manifest = (chart / "manifest.json").read_bytes()
        digest = hashlib.sha256(manifest).hexdigest()
        config = json.loads(manifest)["config"]["digest"].split(":")[-1]
        meta = json.loads((chart / config).read_bytes())
        prefix = "/v2/charts/" + meta["name"] + "/"
        if self.path == "/v2/":
            data, mime = b"{}", "application/json"
        elif self.path in [prefix + "manifests/" + ref for ref in (meta["version"], "sha256:" + digest)]:
            data, mime = manifest, "application/vnd.oci.image.manifest.v1+json"
        elif self.path.startswith(prefix + "blobs/sha256:") and self.path.split(":")[-1] in [p.name for p in chart.iterdir()]:
            data, mime = (chart / self.path.split(":")[-1]).read_bytes(), "application/octet-stream"
        else:
            return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Docker-Content-Digest", "sha256:" + hashlib.sha256(data).hexdigest())
        self.end_headers()
        if self.command == "GET":
            self.wfile.write(data)

    do_HEAD = do_GET


def start(stack, tmp, name):
    controllers = Path(os.environ.get("CONTROLLER_INDEX", os.environ["CHART"])).parent.parent
    args = [controllers / "bin" / name, "--metrics-addr=0", "--health-addr=0",
            "--enable-leader-election=false", "--log-level=info"]
    if name.startswith("source-"):
        (tmp / name).mkdir()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            addr = "127.0.0.1:" + str(sock.getsockname()[1])
        args += ["--storage-path=" + str(tmp / name), "--storage-addr=" + addr, "--storage-adv-addr=" + addr]
    if name in ("kustomize-controller", "helm-controller"):
        args += ["--feature-gates=ExternalArtifact=true"]
    log = stack.enter_context((tmp / (name + ".log")).open("w"))
    proc = stack.enter_context(subprocess.Popen(args, stdout=log, stderr=log,
                              env=dict(os.environ, RUNTIME_NAMESPACE="flux-system", GOMAXPROCS="2", KUBE_FEATURE_WatchListClient="false")))
    def stop():
        proc.terminate()
        try:
            proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            proc.kill()
    stack.callback(stop)
    return proc


def api(path):
    with urlopen(os.environ["K8S_IR_URL"] + path, timeout=4) as response:
        return json.load(response)

def read_manifest(path):
    return json.loads(run(kubectl, "create", "--dry-run=client", "--validate=false", "-f", path, "-o", "json"))


def bootstrap(tmp, host):
    """Bootstrap only the root source and sync. Flux owns everything below them."""
    instance = read_manifest(fixture / "apps/flux-system/flux-operator/instance/helmrelease.yaml")
    values = instance["spec"]["values"]["instance"]
    sync = values["sync"]
    source = run(flux, "create", "source", "git", "flux-system", "--url=http://" + host + "/repo.git",
                 "--branch=main", "--export").replace("spec:", "spec:\n  timeout: 15s")
    root = run(flux, "create", "ks", "flux-system", "--export", "--prune",
               "--source=" + sync["kind"] + "/flux-system", "--path=" + sync["path"])
    folder = tmp / "bootstrap"
    folder.mkdir()
    (folder / "sync.yaml").write_text(root)
    (folder / "kustomization.yaml").write_text(json.dumps({
        "resources": ["sync.yaml"],
        "patches": [p for p in values["kustomize"]["patches"] if p["target"]["kind"] == "Kustomization"],
    }))
    run(kubectl, "create", "--validate=false", "-f", "-",
        stdin=source + "\n---\n" + run(kubectl, "kustomize", folder))


def prepare_git(tmp, host):
    repo = tmp / "work"
    run("git", "init", "--bare", "-b", "main", tmp / "repo.git")
    run("git", "init", "-b", "main", repo)
    apps = repo / "kubernetes/apps"
    shutil.copytree(fixture / "apps/default", apps / "default")
    shutil.copytree(fixture / "components", repo / "kubernetes/components")
    fs = apps / "flux-system"
    fs.mkdir()
    shutil.copy(fixture / "apps/flux-system/artifactgenerator.yaml", fs)
    (fs / "kustomization.yaml").write_text("namespace: flux-system\nresources: [artifactgenerator.yaml]\n")
    hr = apps / "default/echo/app/helmrelease.yaml"
    release = read_manifest(hr)
    spec = release["spec"]
    chart = spec["chart"]["spec"]
    chart.update(url="oci://" + host + "/charts/echo", insecure=True, timeout="15s")
    # Helm's OpenAPI v2 validator expects protobuf. Keep chart schema validation enabled.
    spec.update(timeout="10s", install={"disableOpenAPIValidation": True},
                upgrade={"disableOpenAPIValidation": True})
    values = spec["values"]
    values["httpRoute"]["enabled"] = False
    values["monitoring"]["serviceMonitor"]["enabled"] = False
    values["config"]["metricsEnabled"] = False
    return hr, release


def condition(obj):
    gen = obj["metadata"]["generation"]
    return next((c for c in obj.get("status", {}).get("conditions", [])
                 if c["type"] == "Ready" and c.get("observedGeneration", gen) == gen), {})


def wait_for_revision(procs, rev, previous, broken):
    deadline = time.monotonic() + 55
    observed = {}
    while time.monotonic() < deadline:
        time.sleep(.15)
        for proc in procs:
            if proc.poll() is not None:
                raise RuntimeError(f"{proc.args[0]} exited with {proc.returncode}")
        ks = api("/apis/kustomize.toolkit.fluxcd.io/v1/kustomizations")["items"]
        observed["sync"] = [(k["metadata"]["name"], condition(k)) for k in ks]
        if len(ks) != 2 or not all(condition(k).get("status") == "True" for k in ks):
            continue
        sync = {k["metadata"]["name"]: k["status"] for k in ks}
        if sync["flux-system"].get("lastAppliedRevision") != rev or sync["echo"].get("lastAppliedOriginRevision") != rev:
            continue
        hr = api("/apis/helm.toolkit.fluxcd.io/v2/namespaces/default/helmreleases/echo")
        gen = hr["metadata"]["generation"]
        ready = condition(hr)
        observed["helm"] = ready
        if gen <= previous or ready.get("observedGeneration") != gen:
            continue
        if broken:
            # Helm can time out in the client rate limiter before formatting
            # a resource name. Verify the failed rollout directly.
            if ready.get("status") != "False" or ready.get("reason") != "UpgradeFailed":
                continue
            deployment = api("/apis/apps/v1/namespaces/default/deployments/echo")
            status = deployment.get("status", {})
            observed["deployment"] = status
            if (status.get("observedGeneration") != deployment["metadata"]["generation"]
                    or status.get("updatedReplicas") != 1
                    or status.get("replicas") != 2 or status.get("availableReplicas") != 1):
                continue
        elif ready.get("status") != "True" or hr["status"].get("observedGeneration") != gen:
            continue
        print(f"{time.monotonic() - started:.2f}s  {rev}  HelmRelease generation {gen}  {ready['reason']}", flush=True)
        return gen
    raise AssertionError((rev, observed))


def http_check(address, stage):
    # Enter the server's private network in a child so controller clients keep host loopback.
    enter_network(os.environ["K8S_IR_PID"])
    path = "/check/" + stage
    conn = HTTPConnection(address, 80, timeout=3)
    conn.request("GET", path)
    response = conn.getresponse()
    assert response.status == 200
    echo = json.load(response)
    assert echo["path"] == path and echo["method"] == "GET", echo
    print("HTTP", response.status, echo["path"], echo["os"]["hostname"], flush=True)


def exercise(tmp, host, procs):
    hr, release = prepare_git(tmp, host)
    repo = tmp / "work"
    generation = 0
    for stage in ("install", "break", "repair"):
        broken = stage == "break"
        values = release["spec"]["values"]
        if broken:
            values["readinessProbe"] = {"httpGet": {"port": "missing"}}
        elif stage == "repair":
            del values["readinessProbe"]
        hr.write_text(json.dumps(release, indent=2))
        run("git", "add", ".", cwd=repo)
        run("git", "-c", "user.name=CI", "-c", "user.email=ci@example.test", "commit", "-m", stage, cwd=repo)
        run("git", "push", tmp / "repo.git", "main", cwd=repo)
        rev = "main@sha1:" + run("git", "rev-parse", "HEAD", cwd=repo)
        if stage == "install":
            bootstrap(tmp, host)
        else:
            run(kubectl, "annotate", "-n", "flux-system", "gitrepository", "flux-system",
                "reconcile.fluxcd.io/requestedAt=" + stage, "--overwrite")
        generation = wait_for_revision(procs, rev, generation, broken)
        pods = api("/api/v1/namespaces/default/pods")["items"]
        if stage == "install":
            original = pods[0]["metadata"]["uid"]
        if broken:
            serving, = [p for p in pods if p["metadata"]["uid"] == original]
            assert any(c["type"] == "Ready" and c["status"] == "True"
                       for c in serving["status"]["conditions"]), serving
            pods = [p for p in pods if p["metadata"]["uid"] != original]
        pod, = pods
        ready = next(c["status"] for c in pod["status"]["conditions"] if c["type"] == "Ready")
        assert ready == ("False" if broken else "True"), pod
        probe = pod["spec"]["containers"][0]["readinessProbe"]["httpGet"]
        assert probe["port"] == ("missing" if broken else "http") and probe["path"] == "/readyz", probe
        if broken:
            events = api("/api/v1/namespaces/default/events")["items"]
            assert any(e.get("reason") == "Unhealthy"
                       and e.get("involvedObject", {}).get("uid") == pod["metadata"]["uid"]
                       and "unknown port missing" in e.get("message", "") for e in events), events
        else:
            assert pod["metadata"]["uid"] == original
        service = api("/api/v1/namespaces/default/services/echo")["spec"]
        run_args = [sys.executable, "-B", __file__, service["clusterIP"], stage]
        subprocess.run(run_args, check=True, timeout=6)
        if os.environ.get("GITOPS_PORT"):
            # A separate process can enter the cluster namespace while the Git server runs.
            subprocess.run([sys.executable, "-B", __file__, "serve", json.dumps(service)], check=True)
            return


def main(exercise=exercise):
    tmp = Path(os.environ["TEST_TMPDIR"])
    os.environ.update(GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")
    install = run(flux, "install", "--export", "--components-extra=source-watcher")
    crds = [doc for doc in install.split("\n---\n") if "\nkind: CustomResourceDefinition\n" in doc]
    namespace = "apiVersion: v1\nkind: Namespace\nmetadata: {name: flux-system}"
    run(kubectl, "create", "--validate=false", "-f", "-", stdin="\n---\n".join([namespace] + crds))
    with contextlib.ExitStack() as stack:
        server = stack.enter_context(ThreadingHTTPServer(("127.0.0.1", 0), Sources))
        server.root = tmp
        threading.Thread(target=server.serve_forever, daemon=True).start()
        stack.callback(server.shutdown)
        names = ("source-controller", "source-watcher", "kustomize-controller", "helm-controller")
        procs = [start(stack, tmp, name) for name in names]
        try:
            exercise(tmp, "127.0.0.1:" + str(server.server_port), procs)
        except Exception:
            for name in names:
                print(name, (tmp / (name + ".log")).read_text()[-1400:])
            raise


if __name__ == "__main__":
    if sys.argv[1:2] == ["serve"]:
        serve(json.loads(sys.argv[2]), os.environ["K8S_IR_PID"], int(os.environ["GITOPS_PORT"]))
    elif len(sys.argv) > 1:
        http_check(*sys.argv[1:])
    else:
        main()
