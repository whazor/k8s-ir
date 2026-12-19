"""Run one upstream spec against the cluster provided by k8s_ir_test."""
import os
from pathlib import Path
import subprocess
import sys
import xml.etree.ElementTree as ET

title = os.environ["K8S_IR_CASE"]
tmp = Path(os.environ["TEST_TMPDIR"])
subprocess.run([sys.argv[1], "--provider=local", "--kubeconfig=" + os.environ["KUBECONFIG"],
                "--kubectl-path=" + os.environ["KUBECTL"],
                "--kube-api-content-type=application/json", "--disable-log-dump",
                "--ginkgo.v", "--ginkgo.no-color", "--ginkgo.focus=" + r"\Q" + title + r"\E$",
                "--ginkgo.fail-on-empty", "--report-dir=" + str(tmp), *sys.argv[2:]],
               check=True)

# A dynamically skipped spec can exit zero. Require a real pass for this title.
cases = ET.parse(tmp / "junit_01.xml").iter("testcase")
executed = [(c.get("name"), c.get("status")) for c in cases
            if c.get("name").startswith("[It] ") and c.get("status") != "skipped"]
if executed != [("[It] " + title, "passed")]:
    raise RuntimeError(f"expected exactly one passing conformance spec, got {executed[:3]}")
