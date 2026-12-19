"""Time fresh launches without including preparation or a test subprocess."""
from contextlib import closing
import os
from pathlib import Path
import statistics
import sys
import time

from client import Client
from cluster import prepare_nix, running_server
from hello import run_pod

server, prepare, archive = sys.argv[1:4]
tmp = Path(os.environ["TEST_TMPDIR"])
bundle = tmp / "bundle"
before = time.perf_counter_ns()
image = prepare_nix(prepare, archive, bundle)
print(f"bundle preparation from realized Nix archive: {(time.perf_counter_ns() - before) / 1e6:.3f} ms")
env = dict(os.environ, K8S_IR_BUNDLE=str(bundle))
times = []
for _ in range(50):
    with (tmp / "server.log").open("w+") as log:
        start = time.perf_counter_ns()
        with running_server(server, env, stderr=log) as (_, url), closing(Client(url)) as api:
            assert api("/readyz") == b"ok"
            ready = time.perf_counter_ns()
            end = run_pod(api, image)
            times.append(((ready - start) / 1e6, (end - start) / 1e6))
            assert len(api("/api/v1/pods")["items"]) == 1
            api("/api/v1/namespaces/default/pods/demo", "DELETE")
            assert not api("/api/v1/pods")["items"]
        log.seek(0)
        output = log.read()
        assert "Hello, world!" in output, output
for name, samples in zip(["ready", "first Pod completed"], zip(*times)):
    print(f"{name} n={len(samples)} median={statistics.median(samples):.3f} ms p95={sorted(samples)[int(.95*len(samples))]:.3f} ms")
