Guides | storage

# Copy-on-write volumes

Initialize a database once, then let several tests change their own copies. Bazel caches the steps that produce each volume.

## Try two isolated claims

Configure the [Bazel workload launcher](testing.html#run-workload-tests) before running these tests.

```bash
bazel test --config=pods //tests/volume:branches --nocache_test_results --test_output=all
```

The seed operation writes a value and a marker. Two claims start from the same seed. The test edits the value and removes the marker on the left, then checks that the original files remain on the right.

## Define a seed

Create a recipe named `seed.sh` in your test package. The runner executes it with `/bin/sh -eu` in a disposable Pod.

```bash
echo original > /data/value
touch /data/marker
```

Declare the input and operation in `BUILD.bazel`.

```starlark
load("//build:k8s_ir.bzl", "k8s_volume", "k8s_volume_operation")

k8s_volume(name = "blank")

k8s_volume_operation(
    name = "seed",
    src = "seed.sh",
    image = "registry.k8s.io/e2e-test-images/busybox:1.37.0-1",
    images = "@e2e_images//:images.json",
    layers = "@e2e_images//:layers",
    volumes = {"data": ":blank"},
    mounts = {"data": "/data"},
)
```

## Reuse a previous volume

Point `parent` at a volume or a completed recipe. Bazel reuses the same layer files without running a copy action.

```starlark
k8s_volume(name = "from_seed", parent = ":seed")
```

Pass `volumes = {"default/left": ":from_seed", "default/right": ":seed"}` and `snapshot = "@conformance_images"` to [k8s_test](testing.html#declare-a-fixture). Create matching `k8s-ir-local` claims in the test. Each claim gets its own writable mount, even if both point directly at `:seed`. Replacing a Pod keeps the data. Recreating a claim starts empty.

Use `k8s_run(parent = ":initialized", name = "migrated", src = "migrate.sh")` to save a change for later tests. The recipe inherits its parent's image and mounts. Writes made inside a test disappear when the test ends.

## Copy blocks during a test

Set `block_cow = True` on the test or recipe that mounts a seeded volume. This is useful when many tests each write a few pages of a large database file. The default OverlayFS backend is simpler for small files and works without `/dev/fuse`.

```starlark
load("//build:state.bzl", "k8s_run")

k8s_run(
    name = "changed",
    parent = ":migrated",
    src = "update.sh",
    block_cow = True,
)
```

The same option works on `k8s_test`, `k8s_browser_test` and `k8s_volume_test`. Choose it independently for each consumer. Both backends read and write the same Bazel archives.

One single-threaded IR FUSE process serves all restored claims in a test or recipe. Each claim gets its own directory, writable OverlayFS layer and record of changed pages. The runner bind-mounts only the requested directories into each Pod. Claims can share the same parent files while writing separate 4 KiB pages, even if they change the same file. The helper exits when the test or recipe ends. It needs read and write access to `/dev/fuse` on the runner.

On ext4, a PostgreSQL update used 504 KiB in the writable directory with block copying and 18.63 MiB with the default backend. Median warm time from checkpoint restore to a verified SQL query was about 0.28 seconds for both. Run the comparisons locally with

```bash
bazel test --config=pods --jobs=2 --nocache_test_results --test_output=all //tests/volume:block_cow //tests/volume:volume_cow
bazel test --config=pods --jobs=2 --local_test_jobs=1 --runs_per_test=5 --test_output=all //tests/state:left //tests/state:cow
```

## Run many database tests

Set `worker = True` on sibling `k8s_run` recipes to prepare fixtures with persistent Bazel workers. The workers preload the runner and fork a fresh child for each recipe. Each `k8s_test` still gets a private database, API server and Bazel result. The pool runs locally and shares expanded read-only layers with the tests.

```bash
bazel test --config=pods --jobs=2 --local_test_jobs=2 --strategy=K8sFixture=worker \
  --worker_max_instances=K8sFixture=2 //tests/workers:cow
```

This runs eight SQL scenarios against eight order limits. Two workers can prepare different limits at the same time. Bazel schedules up to two tests at once within the same two-job budget. Editing one SQL scenario reruns eight of the 64 tests. Unchanged fixtures can skip the workers entirely.

Run `tests/workers/benchmark.sh sample` for one limit on both storage backends, or `tests/workers/benchmark.sh full` for all 128 checks and a cached rerun. See `tests/workers/README.md` for the measurement details.

## PostgreSQL example

For new application tests, use the [reusable Bazel rules](fixtures.html#build-a-postgresql-fixture) to reuse a prepared PostgreSQL volume in the Market list browser test.

```bash
bazel test --config=pods //:volume_graph --nocache_test_results
bazel test --config=pods //:volume_sizes --nocache_test_results --test_output=all
```

The graph initializes PostgreSQL, installs VectorChord and migrates a photos table. Two branches update the same row. The test reads the two changed rows and the original. Editing `tests/volume/right.sh` invalidates the right branch and the check.

## Cache boundaries

Each action mounts read-only ancestors under private writable directories. A saved recipe compares copied-up files with their ancestors in 4 KiB blocks. It writes changed blocks when that takes less space than the full file. Bazel tracks the entire chain, so a child archive needs its parents for replay.

Expanding a cached delta uses a filesystem reflink when available, then applies the changed blocks and verifies the result. On ext4, cold expansion copies the file. Checkpoint tests reuse expanded layers locally. The default backend can also copy a whole file on first write. Enabling `block_cow` avoids this second copy while the test runs.

Use synthetic data. Archives and action logs can enter the configured remote cache. See `tests/volume/README.md` for the WAL size comparison and supported file types.
