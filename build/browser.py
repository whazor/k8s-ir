"""Run Playwright against a Kubernetes Service in a restored cluster."""
import json
import os
from pathlib import Path
import subprocess
import sys


def deploy(namespace, service, manifests):
    def kubectl(*args):
        command = [os.environ["KUBECTL"], "-n", namespace, *args]
        return subprocess.check_output(command, text=True)

    for manifest in manifests:
        kubectl("create", "--validate=false", "-f", Path(manifest).name)

    spec = json.loads(kubectl("get", "service", service, "-o", "json"))["spec"]
    if spec["clusterIP"] == "None" or len(spec["ports"]) != 1:
        sys.exit(f"{service} needs a cluster IP and one HTTP port")

    # Wait for the readiness probe to publish an address before opening Chromium.
    try:
        kubectl("wait", "endpoints/" + service, "--timeout=15s",
                "--for=jsonpath={.subsets[*].addresses[*].ip}")
    except subprocess.CalledProcessError:
        print(kubectl("get", "pods", "-o", "wide"), file=sys.stderr)
        raise
    return f"http://{spec['clusterIP']}:{spec['ports'][0]['port']}"


def enter_cluster_network():
    (Path(os.environ["K8S_IR_CGROUP"]) / "cgroup.procs").write_text("0")
    with open(f"/proc/{os.environ['K8S_IR_PID']}/ns/net", "rb") as ns:
        os.setns(ns.fileno(), 0)


if __name__ == "__main__":
    namespace, service, spec, *manifests = sys.argv[1:]
    os.chdir("/data")
    os.environ["PLAYWRIGHT_TEST_BASE_URL"] = deploy(namespace, service, manifests)
    enter_cluster_network()
    os.execl("./playwright.sh", "playwright", "test", Path(spec).name,
             "--workers=1", "--reporter=list", "--output=/tmp/test-results")
