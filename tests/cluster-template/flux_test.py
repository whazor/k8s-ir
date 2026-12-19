"""Build the cluster-template tree using Flux against a disposable k8s-ir API."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import time

from client import Client


def check(api, tmp, kubectl, flux):
    def run(*args, stdin=None):
        return subprocess.check_output(args, text=True, input=stdin, timeout=20)

    def apply(manifest):
        return run(kubectl, "apply", "--validate=false", "-f", "-", stdin=manifest)

    # Use the CLI's bundled CRDs without deploying controllers.
    install = run(flux, "install", "--export", "--components-extra=source-watcher")
    crds = [doc for doc in install.split("\n---\n") if "\nkind: CustomResourceDefinition\n" in doc
            and any("\n  name: " + name + "." in doc for name in
                    ("artifactgenerators", "kustomizations", "helmreleases"))]
    assert len(crds) == 3
    run(kubectl, "create", "--validate=false", "-f", "-", stdin="\n---\n".join(crds))

    # Flux generates kustomization.yaml files, so work on a private copy.
    repo = shutil.copytree("tests/cluster-template/kubernetes", tmp / "repo/kubernetes")
    app = repo / "apps/default/echo/app"
    shutil.copy("tests/cluster-template/http.yaml", app)
    with (app / "kustomization.yaml").open("a") as overlay:
        overlay.write("  - ./http.yaml\n")
    instance = repo / "apps/flux-system/flux-operator/instance/helmrelease.yaml"
    release = json.loads(run(kubectl, "create", "--dry-run=client", "--validate=false",
                             "-f", instance, "-o", "json"))
    values = release["spec"]["values"]["instance"]
    sync = values["sync"]
    root = run(flux, "create", "ks", "flux-system", "--export", "--prune",
               "--source=" + sync["kind"] + "/flux-system", "--path=" + sync["path"])
    bootstrap = tmp / "bootstrap"
    bootstrap.mkdir()
    (bootstrap / "sync.yaml").write_text(root)
    (bootstrap / "kustomization.yaml").write_text(json.dumps({
        "resources": ["sync.yaml"],
        "patches": [p for p in values["kustomize"]["patches"] if p["target"]["kind"] == "Kustomization"],
    }))
    api("/api/v1/namespaces", "POST", {"metadata": {"name": "flux-system"}}, 201)
    apply(run(kubectl, "kustomize", bootstrap))

    def build(ns, name, path):
        return run(flux, "build", "ks", name, "-n", ns, "--path", repo.parent / path,
                   "--strict-substitute")

    apply(build("flux-system", "flux-system", sync["path"]))
    generator = api("/apis/source.extensions.fluxcd.io/v1beta1/namespaces/flux-system/artifactgenerators/apps")
    assert generator["spec"]["pathPattern"] == "@repo/" + sync["path"] + "/{namespace}/{app}"
    children = api("/apis/kustomize.toolkit.fluxcd.io/v1/kustomizations")["items"]
    for child in children:
        ns, name = child["metadata"]["namespace"], child["metadata"]["name"]
        if (ns, name) == ("flux-system", "flux-system"):
            continue
        spec = child["spec"]
        assert spec["retryInterval"] == "2m", child
        assert spec["targetNamespace"] == ns
        if name == "flux-instance":
            assert spec["dependsOn"] == [{"name": "flux-operator"}]
        assert spec["sourceRef"] == {"kind": "ExternalArtifact", "name": Path(spec["path"]).parent.name}
        apply(build(ns, name, spec["path"]))

    releases = api("/apis/helm.toolkit.fluxcd.io/v2/helmreleases")["items"]
    specs = {(r["metadata"]["namespace"], r["metadata"]["name"]): r["spec"] for r in releases}
    assert set(specs) == {
        ("default", "echo"), ("flux-system", "flux-operator"), ("flux-system", "flux-instance"),
        ("kube-system", "coredns"), ("kube-system", "metrics-server"), ("kube-system", "reloader"),
        ("o11y", "prometheus-operator-crds"),
    }, specs.keys()
    for spec in specs.values():
        for action in ("install", "upgrade"):
            assert spec[action]["strategy"]["name"] == "RetryOnFailure"
            assert spec[action]["crds"] == "CreateReplace"
    assert specs["default", "echo"]["values"]["httpRoute"]["hostnames"] == ["{{ .Release.Name }}.example.test"]
    probe(api, "example.test")

    # A second build must read the updated Secret from the API.
    api("/api/v1/namespaces/default/secrets/cluster-secrets", "PATCH",
        {"data": {"SECRET_DOMAIN": "Y2hhbmdlZC50ZXN0"}})
    echo = api("/apis/kustomize.toolkit.fluxcd.io/v1/namespaces/default/kustomizations/echo")
    apply(build("default", "echo", echo["spec"]["path"]))
    updated = api("/apis/helm.toolkit.fluxcd.io/v2/namespaces/default/helmreleases/echo")
    assert updated["spec"]["values"]["httpRoute"]["hostnames"] == ["{{ .Release.Name }}.changed.test"]
    probe(api, "changed.test")


def probe(api, domain):
    pods = "/api/v1/namespaces/default/pods"
    name = "probe-" + domain.split(".")[0]
    script = """
        for i in 1 2 3 4 5 6 7 8 9 10; do
            busybox wget -T 2 -qO- http://echo.default.svc.cluster.local/ |
                busybox grep -Fq "$1" && exit 0
            busybox sleep 0.2
        done
        exit 1
    """
    api(pods, "POST", {"metadata": {"name": name}, "spec": {"restartPolicy": "Never",
        "containers": [{"name": "client", "image": "local/echo:busybox",
                        "command": ["/bin/busybox", "sh", "-c", script, "probe", "echo." + domain]}]}}, 201)
    path = pods + "/" + name
    for _ in range(150):
        status = api(path)["status"]
        if status["phase"] == "Succeeded":
            return
        if status["phase"] == "Failed":
            break
        time.sleep(.05)
    raise AssertionError((status, api(path + "/log"), api(pods + "/echo")["status"]))


api = Client()
check(api, Path(os.environ["TEST_TMPDIR"]), os.environ["KUBECTL"], os.environ["FLUX"])
if port := os.environ.get("ECHO_PORT"):
    from serve import serve
    serve(api("/api/v1/namespaces/default/services/echo")["spec"], os.environ["K8S_IR_PID"], int(port))
