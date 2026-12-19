"""Small API-only test using the same cluster rule as the live Flux test."""
import http.client
import json
import os

host = os.environ["K8S_IR_URL"].split("//")[1]
apply = "application/apply-patch+yaml"
metadata = "application/json;as=PartialObjectMetadata;g=meta.k8s.io;v=v1"


def request(path, method="GET", body=None, code=200, media="application/json", accept="application/json"):
    conn = http.client.HTTPConnection(host, timeout=4)
    try:
        conn.request(method, path, json.dumps(body) if body else None, {"Content-Type": media, "Accept": accept})
        response = conn.getresponse()
        data = response.read()
        assert response.status == code, (path, response.status, data)
        return json.loads(data)
    finally:
        conn.close()


path = "/api/v1/namespaces/default/secrets"
target = path + "/sample?fieldManager=example"
doc = {"kind": "Secret", "apiVersion": "v1", "metadata": {"name": "sample"}, "data": {"k": "YQ=="}}
rv = request(path)["metadata"]["resourceVersion"]
request(target, "PATCH", doc, 404, "application/merge-patch+json")
request(target + "&dryRun=All", "PATCH", doc, 201, apply)
assert request(path)["metadata"]["resourceVersion"] == rv
request(path + "/sample", code=404)
watch = http.client.HTTPConnection(host, timeout=4)
watch.request("GET", path + "?watch=true&resourceVersion=" + rv, headers={"Accept": metadata})
stream = watch.getresponse()
assert stream.status == 200
created = request(target, "PATCH", doc, 201, apply)
event = json.loads(stream.readline())
stream.close()
watch.close()
assert event["type"] == "ADDED"
partial = {"kind": "PartialObjectMetadata", "apiVersion": "meta.k8s.io/v1", "metadata": created["metadata"]}
assert event["object"] == partial
assert request(path + "/sample", accept=metadata) == partial
assert request(path, accept=metadata.replace("Metadata", "MetadataList"))["items"] == [partial]
doc["data"]["k"] = "Yg=="
assert request(target + "&dryRun=All", "PATCH", doc, media=apply)["data"] == doc["data"]
assert request(path + "/sample") == created
assert request(target, "PATCH", doc, media=apply)["data"] == doc["data"]

group = "tests.example.org"
request("/apis/apiextensions.k8s.io/v1/customresourcedefinitions", "POST", {
    "metadata": {"name": "checks." + group},
    "spec": {"group": group, "scope": "Namespaced", "names": {"kind": "Check", "plural": "checks"},
             "versions": [{"name": "v1", "served": True, "storage": True, "subresources": {"status": {}}}]},
}, 201)
base = "/apis/" + group + "/v1"
assert "checks/status" in [item["name"] for item in request(base)["resources"]]
checks = base + "/namespaces/default/checks"
item = request(checks, "POST", {"metadata": {"name": "test"}, "spec": {"n": 1}, "status": {"ready": True}}, 201)
assert item["metadata"]["generation"] == 1 and "status" not in item
item = request(checks + "/test/status", "PATCH", {"status": {"ready": True}, "spec": {"n": 2}})
assert item["metadata"]["generation"] == 1 and item["spec"]["n"] == 1
item = request(checks + "/test", "PATCH", {"status": {"ready": False}, "spec": {"n": 2}})
assert item["metadata"]["generation"] == 2 and item["status"]["ready"]

url = checks + "/test?fieldManager=example"
doc = {"metadata": {"name": "test"}, "spec": {"values": {"probe": {"port": "missing"}, "keep": True}}}
request(url, "PATCH", doc, media=apply)
del doc["spec"]["values"]["probe"]
preview = request(url + "&dryRun=All", "PATCH", doc, media=apply)
assert preview["spec"] == {"n": 2, "values": {"keep": True}}, preview
assert "probe" in request(checks + "/test")["spec"]["values"]
assert request(url, "PATCH", doc, media=apply)["spec"] == preview["spec"]

# A late claim must unblock the Pod in its own namespace. Reusing the name
# after deletion must allocate a different PV and retire the original one.
core = "/api/v1/namespaces/default/"
claims = core + "persistentvolumeclaims"
volumes = "/api/v1/persistentvolumes/"
claim = {"metadata": {"name": "local-data"}, "spec": {
    "storageClassName": "k8s-ir-local", "accessModes": ["ReadWriteOnce"],
    "resources": {"requests": {"storage": "1Gi"}},
}}
consumer = {"metadata": {"name": "consumer"}, "spec": {
    "containers": [{"name": "app", "image": "unavailable",
                    "volumeMounts": [{"name": "data", "mountPath": "/data"}]}],
    "volumes": [{"name": "data", "persistentVolumeClaim": {"claimName": "local-data"}}],
}}
request(core + "pods", "POST", consumer, 201)
assert request(core + "pods/consumer")["status"]["conditions"][0]["reason"] == "Unschedulable"
request(claims, "POST", claim, 201)
assert request(core + "pods/consumer")["spec"]["nodeName"] == "local"
first = request(claims + "/local-data")
assert first["status"]["phase"] == "Bound"
pv = volumes + first["spec"]["volumeName"]
assert request(pv)["spec"]["claimRef"]["uid"] == first["metadata"]["uid"]
request(core + "pods/consumer", "DELETE")
request(claims + "/local-data", "DELETE")
request(pv, code=404)
request(claims, "POST", claim, 201)
assert request(claims + "/local-data")["spec"]["volumeName"] != first["spec"]["volumeName"]

# A browser PVC must not silently bind to scratch space without a disk mapping.
request(claims, "POST", {"metadata": {"name": "unmapped"}, "spec": {
    **claim["spec"], "storageClassName": "k8s-ir-browser",
}}, 201)
unmapped = request(claims + "/unmapped")
assert unmapped["status"]["phase"] == "Pending"
assert not unmapped["spec"].get("volumeName")
