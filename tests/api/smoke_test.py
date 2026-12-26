"""Smoke check for kubectl, API discovery and object lifecycle."""
import json
import os
from pathlib import Path
import signal
import subprocess

from client import Client

tmp = Path(os.environ["TEST_TMPDIR"])
kubectl = os.environ["KUBECTL"]


def smoke(url, api):
    def cli(*args):
        return subprocess.check_output([kubectl, "--server", url, *args], text=True)

    assert "local" in cli("get", "nodes", "-o", "name")
    arch = {"aarch64": "arm64", "x86_64": "amd64"}[os.uname().machine]
    node = api("/api/v1/nodes/local")
    assert node["metadata"]["labels"]["kubernetes.io/arch"] == arch
    assert node["status"]["nodeInfo"]["architecture"] == arch
    assert api("/version")["platform"] == f"linux/{arch}"
    assert "namespace/default" in cli("get", "ns", "-o", "name")
    cli("create", "configmap", "shell-check", "--from-literal=value=hello")
    assert cli("get", "cm", "shell-check", "-o", "jsonpath={.data.value}") == "hello"
    cli("delete", "cm", "shell-check", "--wait=false")
    cli("create", "deployment", "canary", "--image=example:test")
    assert cli("get", "deployment", "canary", "-o", "jsonpath={.spec.template.spec.containers[0].image}") == "example:test"
    cli("delete", "deployment", "canary", "--wait=false")
    for path in ["/apis/unknown/v1/pods", "/api/v1/namespaces//pods",
                 "/api/v1/namespaces/default/pods/x/unhandled", "/api/v1/pods/foo/bar"]:
        api(path, expected=404)
    assert api("/api/v1/")["groupVersion"] == "v1"
    custom_resources(api)
    namespace = tmp / "namespace.json"
    namespace.write_text(json.dumps({"apiVersion": "v1", "kind": "Namespace", "metadata": {"name": "fast"}}))
    cli("create", "--validate=false", "-f", str(namespace))
    path = "/api/v1/namespaces/fast/configmaps"
    doc = {"metadata": {"name": "a"}, "data": {"value": "1"}}
    first = api(path, "POST", doc, 201)
    api(path, "POST", doc, 409)
    assert api(path)["items"] == [first]
    before = api(path)["metadata"]["resourceVersion"]
    dry = api(path + "?dryRun=All", "POST", {"metadata": {"name": "dry"}}, 201)
    assert dry["metadata"]["name"] == "dry"
    preview = api(path + "/a?dryRun=All", "PATCH", {"data": {"value": "dry"}})
    assert preview["data"]["value"] == "dry"
    assert api(path)["metadata"]["resourceVersion"] == before
    api(path + "?dryRun=Other", "POST", {"metadata": {"name": "dry"}}, 400)
    api(path + "/dry", expected=404)
    api(path, "POST", {"metadata": {"name": "bad/name"}}, 422)
    api(path + "?labelSelector=", "DELETE", expected=400)
    assert api(path + "/a") == first
    changed = api(path + "/a", "PATCH", {"data": {"value": "2"}})
    api(path + "/a", "PUT", first, 409)
    assert changed["metadata"]["uid"] == first["metadata"]["uid"]
    assert cli("get", "configmap", "-n", "fast", "a", "-o", "jsonpath={.data.value}") == "2"
    api("/api/v1/namespaces/fast", "DELETE")
    assert api("/api/v1/configmaps")["items"] == []
    api(path + "/a", expected=404)


def custom_resources(api):
    media = "application/json;g=apidiscovery.k8s.io;v=v2;as=APIGroupDiscoveryList"

    def groups():
        result = api("/apis", accept=media + ",application/json")
        assert result["apiVersion"] == "apidiscovery.k8s.io/v2"
        assert api("/apis")["kind"] == "APIGroupList"
        return {entry["metadata"]["name"]: entry["versions"] for entry in result["items"]}

    original = groups()
    core, = api("/api", accept=media)["items"]
    assert core["metadata"]["name"] == ""
    resources = {r["resource"]: r for r in core["versions"][0]["resources"]}
    assert resources["pods"]["scope"] == "Namespaced"
    assert resources["pods"]["shortNames"] == ["po"]
    assert next(r for r in api("/api/v1")["resources"] if r["name"] == "configmaps")["shortNames"] == ["cm"]
    assert any(sub["subresource"] == "status" for sub in resources["pods"]["subresources"])
    definitions = "/apis/apiextensions.k8s.io/v1/customresourcedefinitions"
    for bad in (b"k8s\0\x0a\x7fxx", b"k8s\0" + b"\x80" * 11, b"k8s\0\x0a\0\x12\0"):
        api(definitions, "POST", bad, 400)
    for group in ("one.example.org", "two.example.org"):
        api(definitions, "POST", {
            "metadata": {"name": "pods." + group},
            "spec": {"group": group, "scope": "Cluster", "names": {"kind": "Example", "plural": "pods"},
                     "versions": [{"name": "v1", "served": True, "storage": True,
                                   "schema": {"openAPIV3Schema": {"type": "object", "properties": {
                                       "text": {"type": "string", "enum": ["one.example.org", "two.example.org"]}
                                   }}}}]},
        }, 201)
        path = f"/apis/{group}/v1/pods"
        resource, = groups()[group][0]["resources"]
        assert resource["resource"] == "pods" and resource["scope"] == "Cluster"
        assert resource["responseKind"] == {"group": group, "version": "v1", "kind": "Example"}
        api(path, "POST", {"metadata": {"name": "a"}, "text": "invalid"}, 422)
        api(path, "POST", {"metadata": {"name": "a"}, "text": group}, 201)
    assert not api("/api/v1/pods")["items"]
    for group in ("one.example.org", "two.example.org"):
        path = f"/apis/{group}/v1/pods"
        assert api(path + "/a")["text"] == group
        api(definitions + "/pods." + group, "DELETE")
        api(path, expected=404)
        assert group not in groups()
        api("/apis/" + group, expected=404)
    assert groups() == original
    assert not api("/openapi/v2")["definitions"]


api = Client()
os.kill(int(os.environ["K8S_IR_PID"]), signal.SIGPIPE)
assert api("/readyz") == b"ok"
smoke(os.environ["K8S_IR_URL"], api)
