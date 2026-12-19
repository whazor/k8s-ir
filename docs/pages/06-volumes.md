Guides | storage

# Copy-on-write volumes

Initialize a database once, then let several tests change their own copies. Bazel caches the steps that produce each volume.

## Try two branches

```bash
bazel test //tests/volume:branches --nocache_test_results --test_output=all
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

Pass `volumes = {"default/data": ":seed"}` and `snapshot = "@conformance_images"` to [k8s_ir_test](testing.html#declare-a-fixture). Create a matching `k8s-ir-local` claim in the test. The first claim consumes the restore. Replacing the Pod keeps the data. Recreating the claim starts empty.

## PostgreSQL example

```bash
bazel test //:volume_graph --nocache_test_results
bazel test //:volume_sizes --nocache_test_results --test_output=all
```

The graph initializes PostgreSQL, installs VectorChord and migrates a photos table. Two branches update the same row. The test reads the two changed rows and the original. Editing `tests/volume/right.sh` invalidates the right branch and the check.

## Cache boundaries

Each action unpacks distinct ancestors once and mounts read-only lower layers under private writable directories. Only the changes become a new archive. OverlayFS copies the entire modified file on first write, even for a one-byte edit.

Use synthetic data. Archives and action logs can enter the configured remote cache. See `tests/volume/README.md` for the WAL size comparison and supported file types.
