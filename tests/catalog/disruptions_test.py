from fixture import api, path as pods, pause

jobs = "/apis/batch/v1/namespaces/default/jobs"
for action, failed in (("Count", 1), ("Ignore", 0)):
    job = api(jobs, "POST", {"metadata": {"name": "disrupt"}, "spec": {
        "podFailurePolicy": {"rules": [{"action": action, "onPodConditions": [
            {"type": "DisruptionTarget", "status": "True"}]}]},
        "template": {"spec": {"restartPolicy": "Never",
                              "containers": [{"name": "worker", "image": pause}]}}}}, 201)
    selector = "?labelSelector=batch.kubernetes.io%2Fjob-name%3Ddisrupt"
    original, = api(pods + selector)["items"]
    name = original["metadata"]["name"]
    api(pods + "/" + name + "/eviction", "POST",
        {"apiVersion": "policy/v1", "kind": "Eviction", "metadata": {"name": name}})
    replacement, = api(pods + selector)["items"]
    assert replacement["metadata"]["uid"] != original["metadata"]["uid"]
    assert api(jobs + "/disrupt")["status"]["failed"] == failed, job
    api(jobs + "/disrupt", "DELETE")
