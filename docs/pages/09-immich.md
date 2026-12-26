Testing | image

# Immich

Run a full photo upload against a disposable Immich installation. Replace PostgreSQL and the Immich server, then verify the original bytes after each restart.

## Run a fresh cluster

```bash
bazel test --run_under="$PWD/dev/bpf-token/run" //:immich --nocache_test_results --test_output=all
```

This manual target needs Linux amd64 and [BPF token setup](networking.html#delegate-pod-networking). The first build stages about 1.1 GB of compressed images and expands them in `@immich_images`. Each container gets a private OverlayFS layer over its prepared image. Every fresh test starts with empty claims and runs the database migration.

## What the test checks

Flux installs Immich, Dragonfly and PostgreSQL with VectorChord. The test waits for the applied Git revision and a Ready HelmRelease. It checks both Immich Services, creates an administrator and uploads a generated PNG.

For each replacement the test records the Pod and claim UIDs, deletes the Pod and waits for a new Ready UID. It verifies the original claim UID, signs in again and compares the downloaded image to the upload.

The machine learning service must respond to its health check. Model downloads and inference are disabled.

## Reuse a result

```bash
bazel test --run_under="$PWD/dev/bpf-token/run" //:immich
```

A passing result can be reused when the inputs are unchanged. The [benchmarks](benchmarks.html#immich) distinguish a fresh run with staged images from a Bazel cache hit.

## Storage scope

The local claims last for the test cluster’s lifetime. This covers Pod replacement on one node. Node restart, database failover and external storage are outside the test. For a smaller database fixture, see [Copy-on-write volumes](volumes.html).
