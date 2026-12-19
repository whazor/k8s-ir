# PostgreSQL tests with two Bazel workers

Run from the repository root on Linux with rootless mount namespaces,
CRIU and read/write access to `/dev/fuse`. Nix provides the tools.
The benchmark uses GNU awk for the summary.

```bash
tests/workers/benchmark.sh sample
tests/workers/benchmark.sh full
```

The sample runs eight cases against one order limit on both backends.
The full comparison runs eight limits × eight cases × two backends.
Each command forces test execution once, then repeats with the test cache
enabled. Fixture build actions can hit the cache in both runs.

```text
//tests/state:initialized ── inventory (8,192 rows, 16 MiB stock table)
                                │
                   two K8sFixture workers
                                │
                       eight order limits
                                │
//tests/state:base ──────── app_<limit>
                                │
                   eight SQL files per limit
                        ┌───────┴────────┐
                     64 IR FUSE      64 OverlayFS
```

## How work is divided

`k8s_run(worker = True)` sends a filesystem recipe to a local Bazel
persistent worker. Each worker preloads the Python runner and forks a
child per request so namespace, file descriptor and environment changes
end with the request. Workers and tests reuse immutable expanded layers
in the Bazel output base. Each recipe publishes its own portable delta.

```bash
bazel build --jobs=2 --strategy=K8sFixture=worker \
  --worker_max_instances=K8sFixture=2 //tests/workers:fixtures
```

On a cache miss the log shows the worker PID and request number for
each recipe. A cached build can skip all workers. The pool limit is per
worker key. These eight recipes use the same tool and startup arguments.
There is no need to change NativeLink or start another Bazel server.

`k8s_test` targets remain regular local Bazel tests. Each restores a
private API checkpoint, starts its own PostgreSQL Pod and checks the
initial policy and stock before running one SQL scenario. The two-worker
limit controls recipe preparation. The test concurrency limit is separate.

```bash
bazel test --jobs=2 --local_test_jobs=2 --strategy=K8sFixture=worker \
  --worker_max_instances=K8sFixture=2 //tests/workers:cow
bazel test --jobs=2 --test_output=all //tests/workers:cow_5_transfer
```

The SQL cases cover reservations, restocking, rollbacks, releases, transfers,
deletes, upserts and overselling. Changing one case invalidates only its
eight consumers per backend. Changing one order limit's fixture invalidates
its eight cases per backend. A schema change affects all variants.

## Reading the numbers

`K8S_IR_VOLUME_STATS=1` enables per-claim accounting. The script prints
median mount time, median time from runner start through SQL checks and
PostgreSQL shutdown, median private allocation in KiB, and the sum of
private allocations in MiB. The peak count uses overlapping test intervals.
Allocation is sampled at teardown. The sum excludes shared layers, helpers
and memory, and does not measure peak disk use. Bazel's elapsed time also
includes setup, scheduling and teardown.

On local ext4, two persistent workers each handled four recipes. With
those fixtures cached and two test slots, the full run took 50.1 seconds.

| Backend | Tests | Median mount | Median case | Median private allocation | Sum |
|---|---:|---:|---:|---:|---:|
| OverlayFS | 64 | 11.4 ms | 613.4 ms | 20,672 KiB | 1,292.6 MiB |
| IR FUSE | 64 | 14.2 ms | 616.4 ms | 576 KiB | 36.2 MiB |

An unchanged rerun reused all 128 results. Editing only `oversell.sql`
reran its 16 cases and reused 112 results. In this workload the benefit
was lower private storage use. End-to-end test times were similar.
