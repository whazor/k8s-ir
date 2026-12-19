Testing | storage

# Reusable Bazel fixtures

Test **Market list**, the shopping app from Try it. Bazel builds the same C server and HTML page, prepares PostgreSQL 17 once and gives each run its own writable copy of the database.

<!-- fixture-graph -->

## Choose what to cache

| What the test needs to prove | Recommended starting point |
| --- | --- |
| An API request works on an empty cluster | Use [`k8s_ir_test`](testing.html#declare-a-fixture) and start a fresh server. |
| An application works with an existing schema or dataset | Prepare a [volume](volumes.html) with `k8s_run`. Share the migrated layer across tests. |
| Several tests need the same CRDs, manifests or API objects | Save the prepared server with `k8s_checkpoint` and attach the required images and volumes. |
| CloudNativePG provisions a working primary | Cache the CRDs and run the [real controller](#test-cloudnativepg) in each test. |
| A process can resume from a specific point | Use [a cooperative process checkpoint](#resume-a-worker) for that process. |

The checkpoint examples use rootless containers on Linux x86-64. They require unprivileged user namespaces, nested network namespaces, OverlayFS and a kernel and sandbox that allow CRIU checkpoint and restore. They run without a VM.

## Run the browser test

```bash
bazel test //tests/market:browser
```

Run the same command again with unchanged inputs and look for `(cached) PASSED`. To start fresh Pods while reusing the prepared database, add `--nocache_test_results`.

The browser test uses Playwright to add, check off and remove Apples in Chromium. It reloads the preview after each of the last two actions to verify that PostgreSQL saved the change.

## Build a PostgreSQL fixture

Open `tests/market/BUILD.bazel`. Use `k8s_image` to select the pinned PostgreSQL image and `k8s_run` to initialize a database on an empty volume. The keys in `volumes` and `mounts` must match. A successful Pod exit publishes a reusable layer.

```starlark
{{fixture:postgres empty initialized db}}
```

The checkpoint creates the `market` namespace from `namespace.yaml` before capturing the API server. On restore, the first matching `k8s-ir-local` claim named `postgres` in that namespace gets a private copy of the initialized database. The Market server creates the groceries table and sample rows on its first connection.

For larger datasets, add a second `k8s_run` with `parent = ":initialized"`, a migration script in `src` and its SQL files in `data`. Shut down PostgreSQL cleanly before the script exits. This lets a schema change reuse initialization. See `//tests/state:migrated` and the [SQL startup measurements](benchmarks.html#postgresql-startup) for that separate benchmark.

## Attach the Market list app

The image declares its entrypoint and where each file goes. Bazel builds the executable in `//website:market_server` and packages it with its Nix shared libraries. The `:preview` checkpoint combines the image with the prepared database.

```starlark
{{fixture:market preview}}
```

## Test the Service

`postgres.yaml` defines the volume claim, PostgreSQL Pod and Service. In `market.yaml`, the Market Pod connects to `PGHOST=postgres` through cluster DNS. Its readiness probe calls `/healthz`, which queries the database.

```starlark
{{fixture:browser}}
```

On each uncached run, `k8s_browser_test` restores the checkpoint, creates the workloads and waits for a ready Market endpoint. It sets Playwright’s base URL to the Service address, so the spec can open `/preview` without knowing any IP addresses. Select `:browser` to read the Playwright test or `:preview` to inspect the two Kubernetes manifests.

## Predict what rebuilds

| Edit | What Bazel reruns |
| --- | --- |
| `website/market.c` | Server compilation, image packaging and the browser test |
| `website/market.html`, `website/preview.js` or `tests/market/preview.html` | Image packaging and the browser test |
| `tests/market/namespace.yaml` | API capture and the browser test |
| `tests/market/initdb.sh` | Database initialization and the browser test |
| `market.spec.cjs`, `postgres.yaml` or `market.yaml` | Only `:browser` |

Use synthetic data. Ordinary volume archives and action logs can enter the remote cache. Process snapshots and their derived layers stay local. Expanded volume layers live under the Bazel output base. Pass `--test_env=K8S_IR_UNPACK=always` to measure a fresh extraction.

## Test CloudNativePG

```bash
bazel test --jobs=2 --nocache_test_results //tests/cnpg:operator
```

Use `tests/cnpg/BUILD.bazel` when reconciliation is part of the test. It checkpoints the namespace and CRDs, attaches the controller and PostgreSQL images, and sets `users` on `k8s_test` for authenticated API access. Each restore gets fresh credentials. The first user supplies the kubeconfig identity. The Pod receives a projected token for the explicitly configured `system:serviceaccount:default:pg` identity.

The controller runs as a test process in the private cluster network. It creates a primary Pod and a PVC. The test waits for the primary and verifies a SQL write and read with `kubectl exec`. Operator Deployment rollout and admission webhook registration are outside this test. See [PostgreSQL startup measurements](benchmarks.html#postgresql-startup) for timings.

## Resume a worker

```bash
bazel test --jobs=2 --nocache_test_results //:process_graph
```

In `tests/process/BUILD.bazel`, a trusted UID 0 operation mounts a volume at `/checkpoint` and uses `k8s_run(process = "dump")`. Its worker holds a random value in memory and stops itself with SIGSTOP. Two children use `process = "restore"` to prepare separate inputs before resuming the worker. The final test checks both recovered values against the original digest. Forcing this test to rerun still allows Bazel to reuse the restore actions.

Keep executable mappings and open files at stable paths. The example uses a static Nix BusyBox because CRIU could not resolve the image shell's OverlayFS mapping. This covers one cooperative child. Restoring a running PostgreSQL server or live network connections remains unverified.
