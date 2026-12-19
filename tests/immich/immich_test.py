"""Install Immich from Git and exercise its database across Pod replacement."""
import base64
import json
import os
from pathlib import Path
import secrets
import shutil
import struct
import subprocess
import sys
import time
import zlib
from http.client import HTTPConnection
from socket import create_connection

from gitops import api, condition, flux, kubectl, main, run
from serve import enter_network


def secret(ns, name, **values):
    data = {k: base64.b64encode(v.encode()).decode() for k, v in values.items()}
    run(kubectl, "create", "--validate=false", "-f", "-", stdin=json.dumps({
        "apiVersion": "v1", "kind": "Secret", "metadata": {"namespace": ns, "name": name}, "data": data,
    }))


def install(tmp, host):
    for ns in ("media", "dbms"):
        run(kubectl, "create", "--validate=false", "-f", "-", stdin=f"apiVersion: v1\nkind: Namespace\nmetadata: {{name: {ns}}}")
    password = secrets.token_urlsafe(24)
    secret("dbms", "postgres", POSTGRES_PASSWORD=password)
    config = {k: {"enabled": False} for k in ("map", "reverseGeocoding", "newVersionCheck")}
    config["machineLearning"] = {k: {"enabled": False} for k in ("clip", "facialRecognition", "ocr", "duplicateDetection")}
    secret("media", "immich-secret", DB_HOSTNAME="postgres.dbms.svc.cluster.local", DB_USERNAME="postgres",
           DB_PASSWORD=password, DB_DATABASE_NAME="immich", DB_VECTOR_EXTENSION="vectorchord",
           **{"immich-config.yaml": json.dumps(config)})
    repo = tmp / "work"
    run("git", "init", "--bare", "-b", "main", tmp / "repo.git")
    run("git", "init", "-b", "main", repo)
    apps = repo / "apps"
    apps.mkdir()
    for manifest in Path("tests/immich").glob("*.yaml"):
        shutil.copy(manifest, apps)
    (apps / "chart.yaml").write_text(f"""apiVersion: source.toolkit.fluxcd.io/v1
kind: OCIRepository
metadata:
  name: app-template
  namespace: media
spec:
  url: oci://{host}/charts/app-template
  insecure: true
  interval: 1h
  timeout: 15s
  ref:
    tag: 5.4.0
  layerSelector:
    mediaType: application/vnd.cncf.helm.chart.content.v1.tar+gzip
    operation: copy
""")
    run("git", "add", ".", cwd=repo)
    run("git", "-c", "user.name=CI", "-c", "user.email=ci@example.test", "commit", "-m", "install", cwd=repo)
    run("git", "push", tmp / "repo.git", "main", cwd=repo)
    source = run(flux, "create", "source", "git", "immich", "--url=http://" + host + "/repo.git",
                 "--branch=main", "--export").replace("spec:", "spec:\n  timeout: 15s")
    root = run(flux, "create", "ks", "immich", "--export", "--prune", "--source=GitRepository/immich", "--path=./apps")
    run(kubectl, "create", "--validate=false", "-f", "-", stdin=source + "\n---\n" + root)


def png():
    def chunk(name, body):
        return struct.pack(">I", len(body)) + name + body + struct.pack(">I", zlib.crc32(name + body))
    header = struct.pack(">IIBBBBB", 16, 16, 8, 2, 0, 0, 0)
    pixels = (b"\0" + b"\x00\x88\xff" * 16) * 16
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b"")


def probe(server, ml):
    enter_network(os.environ["K8S_IR_PID"])
    state = json.load(sys.stdin)
    if "expected_peer" in state:
        # A connect4 rewrite exposes the selected Pod as the actual peer.
        with create_connection((server, 2283), timeout=5) as conn:
            peer = conn.getpeername()
            assert peer == (state["expected_peer"], 2283), peer
            print("eBPF", server, "->", peer[0], file=sys.stderr, flush=True)
    headers = {"Content-Type": "application/json"}

    def request(path, data=None, endpoint=(server, 2283)):
        conn = HTTPConnection(*endpoint, timeout=10)
        try:
            if isinstance(data, dict):
                data = json.dumps(data)
            conn.request("GET" if data is None else "POST", path, data, headers)
            response = conn.getresponse()
            body = response.read()
            assert 200 <= response.status < 300, (path, response.status, body[:300])
            return body if path.endswith(("/original", "/ping")) else json.loads(body)
        finally:
            conn.close()

    assert request("/ping", endpoint=(ml, 3003)) == b"pong"
    version = request("/api/server/version")
    assert [version[k] for k in ("major", "minor", "patch")] == [3, 4, 2], version
    credentials = {"email": "ci@example.org", "password": state["password"]}
    if "asset" not in state:
        request("/api/auth/admin-sign-up", dict(credentials, name="CI"))
    login = request("/api/auth/login", credentials)
    headers["Authorization"] = "Bearer " + login["accessToken"]
    if "asset" not in state:
        date = "2026-01-01T00:00:00Z"
        fields = dict(deviceAssetId="test.png", deviceId="ci", fileCreatedAt=date, fileModifiedAt=date)
        headers["Content-Type"] = "multipart/form-data; boundary=immich-test"
        data = b"".join(f'--immich-test\r\nContent-Disposition: form-data; name="{key}"\r\n\r\n{value}\r\n'.encode()
                        for key, value in fields.items())
        data += b'--immich-test\r\nContent-Disposition: form-data; name="assetData"; filename="test.png"\r\n'
        data += b'Content-Type: image/png\r\n\r\n' + png() + b'\r\n--immich-test--\r\n'
        state["asset"] = request("/api/assets", data)["id"]
        headers.pop("Content-Type")
    assert request("/api/assets/" + state["asset"] + "/original") == png()
    if state.get("benchmark"):
        from measure import downloads
        downloads(request, "/api/assets/" + state["asset"] + "/original", png())
    print(state["asset"])


def pod(ns, prefix):
    for obj in api(f"/api/v1/namespaces/{ns}/pods")["items"]:
        if obj["metadata"]["name"].startswith(prefix + "-") and obj["status"].get("containerStatuses", [{}])[0].get("ready"):
            return obj["metadata"]


def exercise(tmp, host, procs):
    install(tmp, host)
    revision = run("git", "rev-parse", "HEAD", cwd=tmp / "work")
    for _ in range(150):
        assert all(p.poll() is None for p in procs)
        releases = api("/apis/helm.toolkit.fluxcd.io/v2/namespaces/media/helmreleases")["items"]
        if releases and condition(releases[0]).get("status") == "True":
            sync = api("/apis/kustomize.toolkit.fluxcd.io/v1/namespaces/flux-system/kustomizations/immich")
            assert sync["status"]["lastAppliedRevision"] == "main@sha1:" + revision
            assert condition(sync).get("status") == "True"
            assert pod("dbms", "dragonfly")
            print(revision, "HelmRelease Ready", flush=True)
            break
        time.sleep(1)
    else:
        raise TimeoutError("Immich did not become ready")
    ips = [api("/api/v1/namespaces/media/services/immich-" + n)["spec"]["clusterIP"] for n in ("server", "machine-learning")]
    state = {"password": secrets.token_urlsafe(24)}

    def verify():
        try:
            if os.environ.get("K8S_IR_NETWORK") == "ebpf":
                name = pod("media", "immich-server")["name"]
                state["expected_peer"] = api("/api/v1/namespaces/media/pods/" + name)["status"]["podIP"]
            state["asset"] = subprocess.check_output(
                [sys.executable, "-B", __file__, *ips], input=json.dumps(state), text=True,
                timeout=90 if state.get("benchmark") else 20).strip()
        except Exception:
            server = pod("media", "immich-server")
            if server:
                print(run(kubectl, "logs", "-n", "media", server["name"])[-5000:])
            raise
        print("Signed in and verified PNG", state["asset"], flush=True)

    verify()
    if os.environ.get("IMMICH_BENCHMARK"):
        from measure import idle
        idle()
        state["benchmark"] = True
        verify()
        del state["benchmark"]
    for ns, name, claim in [("dbms", "postgres", "pgdata"), ("media", "immich-server", "library")]:
        path = f"/api/v1/namespaces/{ns}/persistentvolumeclaims/{claim}"
        pvc = api(path)
        assert pvc["status"]["phase"] == "Bound"
        old = pod(ns, name)
        run(kubectl, "delete", "pod", "-n", ns, old["name"], "--wait=false")
        for _ in range(90):
            new = pod(ns, name)
            # Losing Postgres can restart Immich too. Wait for its HTTP
            # readiness probe before signing in through the Service again.
            if new and new["uid"] != old["uid"] and pod("media", "immich-server"):
                break
            time.sleep(1)
        else:
            raise TimeoutError("Replacement or Immich server not ready after replacing " + name)
        assert api(path)["metadata"]["uid"] == pvc["metadata"]["uid"]
        print(name, old["uid"], "->", new["uid"], flush=True)
        verify()


if __name__ == "__main__":
    if len(sys.argv) > 1:
        probe(*sys.argv[1:])
    else:
        main(exercise)
