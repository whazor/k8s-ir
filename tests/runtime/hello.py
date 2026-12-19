"""Run a real nix-snapshotter Pod through successful exit."""
import time


def run_pod(api, image):
    path = "/api/v1/namespaces/default/pods"
    pod = {"metadata": {"name": "demo"}, "spec": {"restartPolicy": "Never",
           "containers": [{"name": "hello", "image": image}]}}
    submitted = api(path, "POST", pod, 201)
    assert submitted["spec"]["nodeName"] == "local"
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        status = api(path + "/demo")["status"]
        if status["phase"] != "Pending":
            assert status["phase"] == "Succeeded", status
            assert status["containerStatuses"][0]["state"]["terminated"]["exitCode"] == 0
            return time.perf_counter_ns()
        time.sleep(.001)
    raise AssertionError(status)
