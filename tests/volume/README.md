# A PostgreSQL volume graph

```text
empty_volume → pg_init → pg_migrate ┬→ pg_left  ─┐
                                    ├→ pg_right ─┼→ volume_graph
                                    └────────────┘
```

[The Bazel targets](BUILD.bazel) use the PostgreSQL image from the
Immich fixture. The migration installs VectorChord and creates a small
photos table for this example. Each branch changes the same row. The test
starts all three databases in turn, checks their shutdown state and queries
the row. It expects left, right and original respectively.

```sh
bazel test //:volume_graph --nocache_test_results --test_output=all
```

Run it twice. The flag forces the SQL checks to run each time. Bazel can
reuse the five preceding build actions. Edit just `right.sh` and only
`pg_right` and the test need to rerun. After staging, use the same offline
[loopback setup as Immich](../immich/README.md) with `//:volume_graph`.

## Measuring copy-on-write

```sh
bazel test //:volume_sizes --nocache_test_results --test_output=all
```

This runs both PostgreSQL graphs and a file-level copy-up check. Each
operation prints the merged view, the writable upper directory and the
compressed layer size. On a cache hit Bazel skips the operation. Sum the
archive sizes under `bazel-bin/tests/volume` once per distinct file to measure
the cache footprint. Disk allocation counts 512-byte stat blocks, including
subdirectories. Logical sizes count regular file contents. Neither includes
OCI images, Bazel overhead or unrelated temporary files.

A local ext4 run measured the following sizes in MiB for one SQL update.
The complete graph includes initialization, migration and both branches.

| WAL segment | Merged branch | Upper files | Upper allocated | Compressed branch | Compressed graph |
|---|---:|---:|---:|---:|---:|
| 16 MiB (default) | 41.70 | 18.55 | 18.63 | 2.68 | 14.15 |
| 1 MiB (comparison) | 30.70 | 3.55 | 3.63 | 0.62 | 7.94 |

The previous full snapshots took 23.83 MiB compressed for the default
graph. The 1 MiB variant changes only initdb's WAL segment size. The
ordinary graph and Immich retain their original settings. PostgreSQL opens
files for writing even during a read-only query, so include the disposable
test's upper directories when estimating peak workspace usage.

The file test changes a 4 KiB file alongside an untouched 256 MiB file,
then changes one byte of the larger file. OverlayFS copies the entire
modified file into the upper directory. It also checks that a deletion
and a replaced directory remain hidden after replaying the layer.

## Defining operations

Load the rules from `//build:k8s_ir.bzl`. The catalog and layers must
include the recipe's image. Each operation runs one foreground shell script
under `/bin/sh -eu` in a fresh Pod. The script owns database shutdown.
A nonzero exit, timeout or unsupported file fails the action.

```starlark
k8s_volume(name = "blank")

k8s_volume_operation(
    name = "initialized",
    volumes = {"data": ":blank"},
    mounts = {"data": "/data"},
    src = "init.sh",
    image = PG_IMAGE,
    images = "@immich_assets//:images.json",
    layers = "@immich_assets//:layers",
    uid = 999,
)
```

Use the result as input to another operation or `k8s_volume_test` with
the same arguments. For an existing `k8s_ir_test` pass
`volumes = {"dbms/pgdata": ":initialized"}` and create the matching
`k8s-ir-local` PVC in the fixture. The first claim creation consumes the
restore. Pod replacements keep it. A new claim with the same name starts
empty. A recipe with several mounts publishes one output group per claim.
Select one via `filegroup(name = "db", srcs = [":seed"], output_group = "data")`.

## Cache boundaries

Each action runs locally in private Linux user and mount namespaces. It
requires rootless OverlayFS with userxattr and regular-file whiteout support.
Bazel passes the complete ancestor chain as transitive inputs. Each distinct
archive is extracted once within an action. Claims mount these shared,
read-only lower layers under private writable upper directories. Separate
Bazel actions each unpack their own inputs. Only the upper directory becomes
a new compressed archive. Deletions and opaque directories are encoded as
archive metadata. Only directories and regular files are supported. Modes are preserved,
ownership maps to the runtime user, and archive timestamps are normalized.
PostgreSQL generates internal identifiers and timestamps, so rebuilding a
snapshot from scratch can produce different bytes. Use synthetic fixtures
only. Snapshot bytes and action logs may enter the configured remote cache.

The key includes the parent archives, recipe, configuration, runner, server
and declared OCI catalog and layers. Changing an unrelated image in the
same catalog can invalidate an operation. The runner unpacks only the
selected image. The full Immich test still starts from empty claims to
exercise its real migrations.
