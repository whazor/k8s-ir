# Branch an API server and database together

```sh
bazel test --jobs=2 --nocache_test_results --test_output=all //:state_graph
tests/state/benchmark.sh 7
```

The [example](BUILD.bazel) starts PostgreSQL 14 in a new Pod for every
test. Bazel can reuse the initialized database, the migration, and a
running API server with a ConfigMap in its in-memory SQLite database.

```text
empty → initialized → migrated ─┐
fixture.yaml → base ────────────┴→ app ┬→ left
                                       ├→ right
empty → files ─────────────────────────┴→ joined → join
```

Left and right verify the original ConfigMap UID and SQL row, then write
different values under the same keys. Join inherits the migrated database,
adds an independently prepared file volume, and updates the ConfigMap in
a second API checkpoint. It compares a file on one PVC with a SQL result
from the other.

## Build a fixture

Load the five rules from [//build:state.bzl](../../build/state.bzl).

| Rule | What Bazel keeps |
| --- | --- |
| `k8s_image` | A reference, run UID and prepared OCI catalog from an existing `image_snapshot` repository |
| `k8s_volume` | An empty filesystem layer |
| `k8s_run` | One new layer per mounted claim after a successful foreground Pod exit |
| `k8s_checkpoint` | A CRIU API checkpoint, files in `/state`, and references to the branch's image and volume inputs |
| `k8s_test` | The result of a shell or Python test running in a private restore |

Use `k8s_run` with `image`, matching `volumes` and `mounts` dictionaries,
and either an argv list in `command` or a shell recipe in `src`. Subsequent
operations can inherit all three settings with `parent`. Small text inputs
in `data` are written under `/tmp/inputs` by a shell command. Shut down the
database cleanly in the recipe. A failed operation publishes no new layer.

A checkpoint creates the supplied manifests in order with kubectl, then
runs `setup` and `ready` once if supplied. These steps happen before Pod
resources attach. Use them for API objects and assertions. A checkpoint
that only adds volumes or images reuses its parent's process archive.
Changing [schema.sql](schema.sql) invalidates the migration and its consumers
while leaving initialization and the API checkpoint reusable.

```starlark
k8s_checkpoint(
    name = "app",
    parent = ":base",
    volumes = {"db": ":migrated"},
)

k8s_test(
    name = "left",
    parent = ":app",
    src = "check.py",
    args = ["left", PG],
    data = ["//tests:client.py", "//build:operation.py"],
)
```

After restore, the server opens the branch's image catalog and starts its
private network. The test can create Pods and PVCs. The first matching
`k8s-ir-local` claim gets a writable OverlayFS view. Keys are claim names
in `default` or explicit `namespace/claim` pairs. An operation contributes
its own image automatically. Supply other images in `images`. Test files
in `data` appear read-only under `/data` by basename. See the [API fixture](../memory/)
for script environment variables and [volume rules](../volume/) for layer limits.

## First verified SQL read

Seven serial runs per mode on one Linux x86-64 host gave these medians in
milliseconds. The benchmark warms the fixture first and disables test result
reuse. Each run restores the same API checkpoint and uses the same prepared
PostgreSQL image, 1 MiB WAL segments and schema.

| Database preparation | Mount PVC | API ready | PVC creation to SQL | Runner start to SQL |
| --- | ---: | ---: | ---: | ---: |
| Fresh initdb and schema in the test Pod | 0.6 | 127.4 | 851.9 | 1,004.0 |
| Extract cached volume archives each run | 137.6 | 259.2 | 136.1 | 438.8 |
| Reuse expanded lower directories | 4.1 | 121.5 | 120.8 | 281.6 |

The final column starts inside the Python runner before CRIU extraction and
ends when the Pod has checked the expected SQL value. It includes the API
restore, ConfigMap checks, claim creation and Pod launch. It excludes Bazel
startup, image staging, checkpoint builds, later writes and shutdown.
Columns overlap. This measures a single PostgreSQL Pod without a CNPG operator.

## Cache boundaries

The API process and tests stay local. The volume action cache may be shared
remotely. Use synthetic data only. Expanded layers are keyed by archive
SHA-256 under the Bazel output base in `k8s-ir-layers-v1`. Concurrent tests
publish complete directories atomically and mount separate upper directories.
These expansions persist for the lifetime of the output base and have no
separate eviction policy. Pass `--test_env=K8S_IR_UNPACK=always` to bypass
them. The benchmark uses that setting for its archive row.

This requires rootless crun, unprivileged user namespaces, CRIU, nested
network namespaces and OverlayFS. Nested crun reads the host cgroup mount
read-only. Live Pod processes and established connections are outside the
checkpoint. Only the API server resumes from memory.
