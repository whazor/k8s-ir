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

This runs both PostgreSQL graphs and a block replay check. Each
operation prints the merged view, the writable upper directory and the
compressed layer size. On a cache hit Bazel skips the operation. Sum the
archive sizes under `bazel-bin/tests/volume` once per distinct file to measure
the cache footprint. Disk allocation counts 512-byte stat blocks, including
subdirectories. Logical sizes count regular file contents. Neither includes
OCI images, Bazel overhead or unrelated temporary files.

A local ext4 run measured the following sizes in MiB for one SQL update.
The complete graph includes initialization, migration and both branches.

| WAL segment | Merged branch | Upper files | Upper allocated | Cached child | Cached graph |
|---|---:|---:|---:|---:|---:|
| 16 MiB (default) | 41.70 | 18.55 | 18.63 | 0.036 | 6.28 |
| 1 MiB (comparison) | 30.70 | 3.55 | 3.63 | 0.036 | 5.98 |

The previous file-level archives took 2.68 MiB per child and 14.15 MiB
for the default graph. The 1 MiB variant changes only initdb's WAL segment size. The
ordinary graph and Immich retain their original settings. PostgreSQL opens
files for writing even during a read-only query, so include the disposable
test's upper directories when estimating peak workspace usage.

The file test changes a 4 KiB file alongside an untouched 256 MiB file,
then changes one byte of the larger file. On ext4, OverlayFS copies the
entire modified file into the upper directory. A separate one-byte edit
in 8 MiB of seeded random data produced a 4,521-byte child archive versus
8,391,514 bytes for the same upper directory stored as full files.
The test checks deletions, replaced directories, resizing, checksum
failures and isolation across cold and warm cache restores.

## Live block copy-on-write

Pass `block_cow = True` to the consuming test or recipe to use
[`//pkg/cow:cow`](../../pkg/cow/filesystem.ll). The IR process runs in
the runner's private mount namespace. It needs a usable `/dev/fuse`.
Each mount keeps an in-memory page map and a sparse writable directory.
The map lives for one mount. Saved recipes read the merged view before
unmounting and produce the usual portable block archives.

```sh
bazel test --jobs=2 --nocache_test_results --test_output=all //tests/volume:volume_graph //tests/volume:volume_cow
bazel test --jobs=2 --local_test_jobs=1 --runs_per_test=5 --nocache_test_results --test_output=all //tests/volume:block_cow //tests/state:left //tests/state:cow
```

Local ext4 results with the same parent data for each pair follow.
Timings are medians of five runs. The PostgreSQL update uses the
default 16 MiB WAL graph. The startup comparison uses the smaller
checkpoint fixture in `tests/state` with warm local layers.

| Measurement | OverlayFS | IR FUSE |
|---|---:|---:|
| 256 MiB file, one byte written and synced | 150.85 ms | 1.43 ms |
| Private file allocation after that write | 256 MiB + 4 KiB | 8 KiB |
| PostgreSQL update, private directory allocation | 18.63 MiB | 504 KiB |
| Warm PVC mount | 4.4 ms | 7.0 ms |
| Restore through first verified SQL read | 280.8 ms | 283.0 ms |

Allocation includes filesystem metadata reported by `st_blocks`. It
excludes shared expanded archives, their sparse metadata mirrors, and
the helper process. The large-file timer starts just before opening for
write and ends after fsync and close. Cold extraction and saving a new
archive still scale with file size. Use this backend for disposable
fixtures with small writes to large files. One helper serves all restored
claims in a test or recipe. It serializes requests across claims and
provides no recovery of unsaved changes after a crash. The block test
checks that twelve claims share one helper, retain independent writes
and release all mounts and the process on exit.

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

Use `k8s_volume(name = "copy", parent = ":initialized")` to name a copy
without running a build action. Each claim gets its own writable mount.
You can also use the result directly in another operation or `k8s_volume_test` with
the same arguments. For a fresh server, pass
`volumes = {"dbms/pgdata": ":initialized"}` to `k8s_test` and create the matching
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
Bazel volume actions each unpack their own inputs. Checkpoint tests can reuse
expanded layers in the local Bazel output base. Each new archive encodes
modified files as 4 KiB blocks relative to an ancestor at the same path,
falling back to full contents for new files and when the patch would be
as large as the file. Snapshotting scans the copied-up files. Restore
reflinks the base file where supported, otherwise copies it, applies the
blocks and checks the resulting SHA-256 digest. The runner needs all
ancestor archives to replay a child. Deletions and opaque directories are encoded as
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
