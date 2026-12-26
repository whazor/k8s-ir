"""Run one test process with an isolated home, kubeconfig and optional image store."""
from contextlib import contextmanager, ExitStack
import json
import os
from pathlib import Path
import re
import secrets
import ssl
import subprocess
import sys
from urllib.request import urlopen


@contextmanager
def running_server(server, env, stderr=None):
    """A fresh server per invocation, including for restart and timing tests."""
    with subprocess.Popen([server], stdout=subprocess.PIPE, stderr=stderr, text=True, env=env) as proc:
        try:
            url = proc.stdout.readline().strip()
            scheme = "https" if env.get("K8S_IR_CERT") else "http"
            if not url.startswith(f"{scheme}://127.0.0.1:"):
                raise RuntimeError(f"k8s-ir failed to start, got {url!r}")
            yield proc, url
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()


def restore_images(snapshot, store, *additional):
    # mount_root in pkg/runtime/rootfs.ll already supplies a private OverlayFS
    # upper per container. Share only the image lowerdirs. Keep the writable
    # cluster state, scratch and newly provisioned PVCs on the test filesystem.
    base = snapshot.resolve().parent
    store.mkdir(mode=0o700)
    (store / "scratch").mkdir(mode=0o700)
    (store / "resolv.conf").write_bytes((base / "resolv.conf").read_bytes())
    images = {}
    for catalog in (snapshot, *additional):
        base = catalog.resolve().parent
        for ref, image in json.loads(catalog.read_text()).items():
            if ref in images:
                raise ValueError(f"duplicate image reference {ref}")
            images[ref] = image
            digest = image["digest"].removeprefix("sha256:")
            if not re.fullmatch("[0-9a-f]{64}", digest) or not (base / digest).is_dir():
                raise ValueError(f"invalid or missing image root for {ref}")
            if not (store / digest).is_symlink():
                (store / digest).symlink_to(base / digest)
            spec = image["spec"]
            spec["root"]["path"] = str(store / spec["root"]["path"])
            for mount in spec["mounts"]:
                if mount["type"] == "bind":
                    mount["source"] = str(store / mount["source"])
    (store / "catalog.json").write_text(json.dumps(images))


def prepare_nix(prepare, image, bundle):
    archive = Path(image).read_text().strip()
    subprocess.run([sys.executable, "-B", prepare, archive, bundle], check=True)
    return "nix:0" + archive


def configure_tls(tmp, cluster, config):
    cert, key = str(tmp / "tls.crt"), str(tmp / "tls.key")
    subprocess.run([cluster["K8S_IR_OPENSSL"], "req", "-x509", "-newkey", "ed25519",
                    "-noenc", "-keyout", key, "-out", cert, "-subj", "/CN=localhost",
                    "-addext", "subjectAltName=IP:127.0.0.1,IP:10.43.0.1,IP:10.42.0.1,"
                    "DNS:kubernetes.default.svc,DNS:kubernetes.default.svc.cluster.local"], check=True)
    cluster.update(K8S_IR_CERT=cert, K8S_IR_KEY=key)
    config["clusters"][0]["cluster"]["certificate-authority"] = cert
    users = json.loads(cluster["K8S_IR_USERS"])
    if users:
        tokens = {secrets.token_hex(32): user for user in users}
        cluster["K8S_IR_TOKENS"] = json.dumps(tokens)
        config["contexts"][0]["context"]["user"] = users[0]
        config["users"] = [{"name": user, "user": {"token": token}} for token, user in tokens.items()]
    return ssl.create_default_context(cafile=cert)


def main():
    with ExitStack() as stack:
        return run(stack)


def run(stack, volume_parents=None):
    split = sys.argv.index("--")
    server, kubectl, test, *catalog = sys.argv[1:split]
    tmp = Path(os.environ["TEST_TMPDIR"])
    config_path = tmp / "kubeconfig"
    env = dict(os.environ, HOME=str(tmp), KUBECONFIG=str(config_path),
               KUBECTL=str(Path(kubectl).absolute()), NO_PROXY="127.0.0.1,localhost")
    cluster = dict(env)
    snapshot = env.get("K8S_IR_SNAPSHOT")
    local = json.loads(env.get("K8S_IR_LOCAL_IMAGES", "[]"))
    if snapshot or catalog or local:
        store = tmp / "images"
        if local:
            first, *others = [Path(path) / "catalog.json" for path in local]
            restore_images(first, store, *others)
        elif snapshot:
            restore_images(Path(snapshot), store)
        else:
            prepare, index = catalog
            only = env.get("K8S_IR_ONLY_IMAGE")
            subprocess.run([sys.executable, "-B", prepare, index, store] + ([only] if only else []), check=True)
        if seeds := env.get("K8S_IR_VOLUMES"):
            from volume import restore
            restore(stack, store, json.loads(seeds), volume_parents)
        env["K8S_IR_IMAGES"] = str(store)
        cluster.update(K8S_IR_IMAGES=str(store), K8S_IR_NETWORK=env.get("K8S_IR_NETWORK", "rootless"))
    log = None
    if image := env.get("K8S_IR_NIX_IMAGE"):
        bundle = tmp / "bundle"
        env["K8S_IR_IMAGE"] = prepare_nix(env["K8S_IR_NIX_PREPARE"], image, bundle)
        cluster["K8S_IR_BUNDLE"] = str(bundle)
        log = stack.enter_context((tmp / "server.log").open("w+"))
        env["K8S_IR_LOG"] = log.name

    config = {
        "apiVersion": "v1", "kind": "Config", "current-context": "ir",
        "clusters": [{"name": "ir", "cluster": {}}],
        "contexts": [{"name": "ir", "context": {"cluster": "ir"}}],
    }
    context = configure_tls(tmp, cluster, config) if "K8S_IR_OPENSSL" in cluster else None
    with running_server(server, cluster, stderr=log) as (proc, url):
        with urlopen(url + "/readyz", timeout=5, context=context) as response:
            assert response.read() == b"ok"
        config["clusters"][0]["cluster"]["server"] = url
        config_path.touch(mode=0o600)
        config_path.write_text(json.dumps(config))
        env.update(K8S_IR_PID=str(proc.pid), K8S_IR_URL=url)
        command = [sys.executable, "-B", test] if test.endswith(".py") else [str(Path(test).absolute())]
        return subprocess.call(command + sys.argv[split+1:], env=env)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--restore"]:
        output, first, *others = map(Path, sys.argv[2:])
        restore_images(first / "catalog.json", output.absolute(), *(p / "catalog.json" for p in others))
    else:
        sys.exit(main())
