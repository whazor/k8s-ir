Getting started | book

# Introduction

k8s-ir is a lightweight Kubernetes implementation written in LLVM IR. Start a fresh cluster for each test in milliseconds.

<img class="hero" src="assets/cluster.svg" alt="An exploded view of a Kubernetes server stack connected to four containers" width="840" style="aspect-ratio:840/284">

## Run your first test

From the repository root, run the smoke test. Bazel builds the server, starts a private cluster, and shuts it down when the test finishes.

```bash
bazel test //:smoke
```

Use Bazel on Linux amd64 or arm64 with the system or Nix toolchain. The [quickstart](quickstart.html) covers prerequisites and shows how to start a cluster you can inspect with `kubectl`.

## How it works

The API server, controllers and scheduler run in a single process. SQLite stores cluster state. When a Pod starts, the runtime launches its containers with `crun` using images prepared ahead of time.

Each container sees its own writable layer over a shared image. A test can change files, create claims and replace Pods without changing what the next test sees.

- [Architecture](architecture.html) follows a Pod from API request to process exit.
- [Testing with Bazel](testing.html) shows how to add a test with its own cluster and cache entry.
- [Copy-on-write volumes](volumes.html) shows how to branch from a prepared database.

## Performance

Across 50 local launches, the median time to a ready API was **16.4 ms**. A first Pod finished in **60.5 ms** from launch, including the readiness request. See the [benchmark setup and results](benchmarks.html) for the exact workload.

## Where it fits

Use k8s-ir for development and CI on trusted machines. It implements a [subset of Kubernetes](conformance.html) on one node. The default development API accepts anonymous requests and can launch workloads. Keep it on loopback and use disposable data.
