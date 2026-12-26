# Resume a process in two Pods

```sh
bazel test --jobs=2 --nocache_test_results //:process_graph
```

The [fixture](BUILD.bazel) uses `k8s_run(process = "dump")` with a PVC
mounted at `/checkpoint`. Its command starts a child in a new session.
The [worker](worker.sh) saves a digest of a random value, keeps the value
in memory and sends itself SIGSTOP. PID 1 uses rootless CRIU to save the
child to the PVC. Bazel caches the resulting layer locally.

Two `k8s_run(process = "restore")` actions inherit that volume and image.
Each command prepares private inputs before PID 1 restores the child and
sends it SIGCONT. The final test mounts all three views. It verifies both
resumed values against the original digest, checks the distinct branch
outputs and checks the parent for unexpected writes.

## Reuse the fixture worker

The two restore actions opt into the existing `K8sFixture` worker.
Run them with one worker to check reuse on cache misses.

```sh
timeout 30m bazel test --jobs=1 --strategy=K8sFixture=worker \
  --worker_max_instances=K8sFixture=1 --nocache_test_results --test_output=all //:process_graph
```

Look for one worker process with two request numbers on an uncached build.
Bazel can reuse fixture outputs even when it runs the test again.
Use `--strategy=K8sFixture=standalone` for the same recipes without a persistent worker.

The worker forks the Python runner for each recipe. CRIU restores the stopped workload in a new Pod.
The worker keeps no live application or network connections between requests.
The process volumes stay local. The worker unpacks them privately instead of sharing expanded memory images across requests.

Use trusted test commands only. These operations run as UID 0 in a private
user namespace with namespaced checkpoint capabilities and read-only access
to the Nix store. Keep the executable, mapped libraries and open files
available at the same paths. This example uses a static Nix BusyBox because
unprivileged CRIU failed to resolve mappings for the image's OverlayFS shell.
Keep the worker script in both actions because the shell keeps it open.
The target exercises a stopped child without live connections. It does
not snapshot the Kubernetes Pod sandbox or the PostgreSQL server.

The dump and restore actions and derived layers stay local. Forcing the
final test to run again still reuses cached branch outputs. Change the
worker to rebuild the dump and both branches, or change one restore
command to rebuild only that branch.
