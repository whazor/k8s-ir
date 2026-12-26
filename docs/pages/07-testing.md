Testing | test

# Testing with Bazel

Give each case a separate target, fresh cluster and independent cache entry. A failed test can be rerun by its label.

## Run workload tests

API-only tests and disposable guest tests need no host BPF delegation. For native Pod tests, follow [BPF token setup](networking.html#delegate-pod-networking) on a trusted disposable runner. Add these entries to your personal Bazel configuration, replacing the example path with the absolute checkout path.

```text
test:pods --run_under=/path/to/k8s-ir/dev/bpf-token/run
build:pods --define=K8S_IR_BPF_LAUNCHER=/path/to/k8s-ir/dev/bpf-token/run
```

Use `--config=pods` when testing workloads. The first option wraps the test. The second wraps volume recipes that run Pods during the build.

## Choose a fixture

For tests that share a migrated database or a prepared API server, follow [Reusable Bazel fixtures](fixtures.html).

The API and catalog packages discover files ending in `_test.py`. The runtime package declares its fixtures explicitly.

| Directory | Cluster setup |
| --- | --- |
| `tests/api` | Empty HTTP server |
| `tests/runtime` | BusyBox from a local layer or the Nix hello image |
| `tests/catalog` | HTTPS and a shared OCI image snapshot |

Add `tests/api/readiness_test.py` with this content.

```python
from client import Client

api = Client()
assert api("/readyz") == b"ok"
assert api("/api/v1/nodes")["items"][0]["metadata"]["name"] == "local"
```

Bazel removes the filename suffix to derive the label.

```bash
bazel test //tests/api:readiness
```

## Declare a fixture

Use a package-local `BUILD.bazel` for a custom image, identity or manifest. This example starts a TLS server, creates a token for the admin user and mounts prepared images.

```starlark
load("//build:state.bzl", "k8s_test")

k8s_test(
    name = "nodes",
    src = "nodes.py",
    snapshot = "@conformance_images",
    users = ["system:admin"],
)
```

Create `nodes.py` beside it. The runner sets `KUBECONFIG` for the first user and passes the path to the pinned kubectl.

```python
import os
import subprocess

subprocess.run([os.environ["KUBECTL"], "get", "nodes"], check=True)
```

The runner waits for `/readyz` before calling the script. It also exposes `K8S_IR_URL` and `K8S_IR_PID`. Tests that restart the server themselves use `k8s_ir_process_test`.

To reuse prepared state, set `parent` on [`k8s_test`](bazel-rules.html#k8s_test) and move the image and volume declarations to the [checkpoint](bazel-rules.html#k8s_checkpoint). Each test restores its own copy.

## Test a browser against a restored database

```bash
bazel test --config=pods //tests/market:browser
```

The [Market fixture](fixtures.html) restores an initialized database and starts separate PostgreSQL and Market Pods. Playwright drives Chromium through the website's sandboxed iframe and message channel. It adds an item, checks it off, reloads to verify the change, then removes it and reloads again.

Bazel gets Playwright and Chromium from Nix. The test opens the preview through the Market Service inside the cluster network, so it skips the website's VM boot sequence.

## Control cache reuse

```bash
bazel test --config=pods --jobs=2 //...
bazel test --config=pods //tests/catalog:probes --nocache_test_results --test_output=all
```

The first command runs all default targets. The second forces a new cluster for one check while keeping build outputs and staged images. Declare extra files with `data` so Bazel can invalidate the right test.

## Explore the suites

- [GitOps](gitops.html) deploys a chart and recovers from a broken readiness probe.
- [Immich](immich.html) tests real application state across Pod replacement.
- [Conformance](conformance.html) runs individual upstream Kubernetes specifications.
