"""Single-node controller contracts with a local Bazel image."""
import gzip
import hashlib
import io
from pathlib import Path
import tarfile
import tempfile
import time

from client import Client
from prepare import cache_layer, unpack


def check_layer_cache():
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        blob = root / "layer.gz"
        layers = []
        for files in ({"bin/keep": b"shared", "old": b"remove", "app": b"v1"},
                      {".wh.old": b"", "app": b"v2"}):
            raw = io.BytesIO()
            with tarfile.open(fileobj=raw, mode="w") as archive:
                for name, data in files.items():
                    entry = tarfile.TarInfo(name)
                    entry.mode = 0o755
                    entry.size = len(data)
                    archive.addfile(entry, io.BytesIO(data))
            blob.write_bytes(gzip.compress(raw.getvalue()))
            digest = hashlib.sha256(raw.getvalue()).hexdigest()
            cache_layer(blob, root / digest, "sha256:" + digest)
            layers.append(root / digest)
        try:
            cache_layer(blob, root / "invalid", "sha256:" + "0" * 64)
        except ValueError as exc:
            assert "digest mismatch" in str(exc)
        else:
            raise AssertionError("accepted a layer with a wrong DiffID")
        assert not (root / "invalid").exists()
        blob.unlink()
        first, second = root / "first", root / "second"
        first.mkdir()
        second.mkdir()
        unpack(first, layers[:1])
        unpack(second, layers)
        assert (first / "bin/keep").samefile(second / "bin/keep")
        assert (first / "bin/keep").stat().st_mode & 0o777 == 0o755
        assert (first / "old").exists() and not (second / "old").exists()
        assert (first / "app").read_bytes() == b"v1"
        assert (second / "app").read_bytes() == b"v2"


def check(api, image):
    apps = "/apis/apps/v1/namespaces/default/"
    jobs = "/apis/batch/v1/namespaces/default/jobs"
    pods = "/api/v1/namespaces/default/pods"
    deployments = apps + "deployments"
    replicasets = apps + "replicasets"
    template = {"metadata": {"labels": {"app": "demo"}},
                "spec": {"containers": [{"name": "demo", "image": "unavailable"}]}}
    spec = {"replicas": 2, "selector": {"matchLabels": {"app": "demo"}}, "template": template}
    body = {"metadata": {"name": "demo"}, "spec": spec}
    api(deployments, "POST", {**body, "spec": {**spec, "template": {**template, "metadata": None}}}, 422)
    assert not api(pods)["items"]
    deployment = api(deployments, "POST", body, 201)
    rs, = api(replicasets)["items"]
    assert rs["metadata"]["ownerReferences"][0]["uid"] == deployment["metadata"]["uid"]
    revision = "deployment.kubernetes.io/revision"
    assert deployment["metadata"]["annotations"][revision] == rs["metadata"]["annotations"][revision] == "1"
    label = rs["spec"]["selector"]["matchLabels"]["pod-template-hash"]
    assert label == rs["metadata"]["labels"]["pod-template-hash"]
    assert deployment["status"]["readyReplicas"] == 0
    original = api(pods)["items"]
    assert len(original) == 2
    for pod in original:
        assert pod["metadata"]["labels"]["pod-template-hash"] == label
        assert pod["metadata"]["ownerReferences"][0]["uid"] == rs["metadata"]["uid"]
    api(pods + "/" + original[0]["metadata"]["name"], "DELETE")
    replaced = api(pods)["items"]
    assert len(replaced) == 2 and original[0] not in replaced and original[1] in replaced
    scale = deployments + "/demo/scale"
    assert api(scale)["status"]["replicas"] == 2
    assert api(scale, "PATCH", {"spec": {"replicas": 1}})["kind"] == "Scale"
    assert len(api(pods)["items"]) == 1
    api(scale, "PATCH", {"spec": {"replicas": -1}}, 422)
    api(scale, "PATCH", {"spec": {"replicas": None}}, 422)
    api(scale, "PUT", {"spec": {}}, 422)
    assert len(api(pods)["items"]) == 1
    api(scale, "PUT", {"apiVersion": "autoscaling/v1", "kind": "Scale", "spec": {"replicas": 3}})
    assert len(api(pods)["items"]) == 3
    template["spec"]["containers"][0]["image"] = "updated"
    api(deployments + "/demo", "PATCH", {"spec": {"template": template}})
    updated, = api(replicasets)["items"]
    assert updated["metadata"]["uid"] != rs["metadata"]["uid"]
    assert updated["metadata"]["annotations"][revision] == "2"
    assert updated["metadata"]["labels"]["pod-template-hash"] != label
    assert len(api(pods)["items"]) == 3
    assert all(p["spec"]["containers"][0]["image"] == "updated" for p in api(pods)["items"])
    # Exercise the top bit and the full-width mask in the native reconciler.
    api(scale, "PATCH", {"spec": {"replicas": 64}})
    assert len(api(pods)["items"]) == 64
    api(scale, "PATCH", {"spec": {"replicas": 65}}, 422)
    api(scale, "PATCH", {"spec": {"replicas": 0}})
    assert not api(pods)["items"]
    api(scale, "PATCH", {"spec": {"replicas": 1}})
    api(deployments + "/demo", "DELETE")
    assert not api(replicasets)["items"] and not api(pods)["items"]

    template["spec"].update(restartPolicy="Never", containers=[{"name": "hello", "image": image}])
    job = api(jobs, "POST", {"metadata": {"name": "hello"}, "spec": {"template": template}}, 201)
    assert job["status"]["active"] == 1
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        job = api(jobs + "/hello")
        if not job["status"]["active"]:
            break
        time.sleep(.005)
    assert job["status"].get("succeeded") == 1, job
    child, = api(pods)["items"]
    assert child["status"]["phase"] == "Succeeded"
    assert b"Hello, world!" in api(pods + "/" + child["metadata"]["name"] + "/log")
    api(jobs + "/hello", "DELETE")
    assert not api(pods)["items"]

    batch = {"metadata": {"name": "batch"}, "spec": {
        "template": template, "parallelism": 2, "completions": 5}}
    job = api(jobs, "POST", batch, 201)
    assert job["status"]["active"] == 2
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        status = api(jobs + "/batch")["status"]
        assert status["active"] <= 2 and not status["failed"], status
        if not status["active"]:
            break
        time.sleep(.01)
    assert status["succeeded"] == 5 and status["conditions"][0]["type"] == "Complete", status
    children = api(pods + "?labelSelector=batch.kubernetes.io%2Fjob-name%3Dbatch")["items"]
    assert len({p["metadata"]["uid"] for p in children}) == 5
    assert all(p["status"]["phase"] == "Succeeded" for p in children)
    api(jobs + "/batch", "DELETE")
    assert not api(pods)["items"]


check_layer_cache()
check(Client(), "local/echo:busybox")
