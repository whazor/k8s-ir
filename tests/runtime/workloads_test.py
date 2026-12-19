"""Single-node controller contracts using an actual nix-snapshotter image."""
import os
from pathlib import Path
import time

from client import Client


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



check(Client(), os.environ["K8S_IR_IMAGE"])
assert "Hello, world!" in Path(os.environ["K8S_IR_LOG"]).read_text()
