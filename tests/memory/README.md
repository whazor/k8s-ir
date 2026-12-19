# Branch tests from a running API server

Run the suite twice on Linux x86-64 with Bazel and Nix.

```sh
bazel test --jobs=2 --nocache_test_results --test_output=all //:memory_graph
```

```text
seed ──┬── original
       └── migrated ──┬── left
                      ├── right
                      └── smoke
```

[seed.sh](seed.sh) uses kubectl to label a namespace with a random token.
The API server keeps the namespace in its in-memory SQLite database. The
script writes the expected token to a separate file under `/state`.

[migrate.py](migrate.py) resumes that process, checks the token, patches a
label, and saves a second checkpoint. [branch.py](branch.py) checks that
the original sees the old version and both migrated copies see the new one.
All three create the same ConfigMap and file with different contents.
The fourth test runs the existing [API smoke test](../api/smoke_test.py)
on another copy of the migrated server.

Look for the same namespace UID in the three branch logs. On the second
run Bazel reuses both archives and runs the tests again. Changing a test
leaves both setup actions cached. Changing the migration rebuilds only
the second archive and invalidates tests that depend on it.

## Define a fixture

The [example BUILD file](BUILD.bazel) uses two [Bazel rules](../../build/memory.bzl).

```starlark
load("//build:memory.bzl", "k8s_memory_snapshot", "k8s_memory_test")

k8s_memory_snapshot(
    name = "seed",
    setup = "seed.sh",
    tags = ["manual"],
)

k8s_memory_snapshot(
    name = "migrated",
    parent = ":seed",
    setup = "migrate.py",
    data = ["//tests:client.py"],
    tags = ["manual"],
)

k8s_memory_test(
    name = "left",
    snapshot = ":migrated",
    src = "branch.py",
    args = ["left"],
    data = ["//tests:client.py"],
)
```

Both rules accept script arguments and read-only data files. Each file
appears at `/data/<basename>`, so use unique filenames. Python can import
modules from `/data`. Scripts ending in `.py` run with Python. Other scripts
run with Bash and `-eu`. A nonzero exit fails the action.

- The working directory `/state` travels with the server. Use `/tmp` for scratch files.
- Use `K8S_IR_URL` and `K8S_IR_PID` for the local server, or `"$KUBECTL"`
  with the generated `KUBECONFIG`. Only loopback is available.
- Finish requests and close watches before setup exits. The runner sends
  SIGUSR1 to the opt-in server. Its event loop closes the listener and
  stops the process. CRIU saves its memory and registers. After restore,
  SIGCONT lets the server bind the port again before the next script runs.

## Requirements and limits

Each action starts a separate rootless crun container. The host needs
unprivileged user namespaces and a kernel that allows CRIU checkpoint and
restore. An enclosing sandbox that prevents tracing can block capture.
The runner uses CRIU inside the container and requires no host root access.

Only the API server process and `/state` are saved. This fixture has no
Pod image store and does not restore running Pods, setup helpers, or open
network sessions. The [state graph](../state/) attaches images and cached
volumes after restore so a test can start new Pods against the resumed API.

Checkpoints contain raw process memory, including any credentials and random
state. Use trusted scripts and synthetic data. Capture and tests run locally
with remote caching disabled. Treat the archives under
`bazel-bin/tests/memory/` as machine-local build outputs.
