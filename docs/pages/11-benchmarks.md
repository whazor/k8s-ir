Reference | speed

# Benchmarks

Time a new cluster, a complete application test, or a Bazel cache hit. Each measures a different part of the development loop.

## Cluster startup

One local run launched 50 server processes with empty databases and a prepared Nix hello image. Both measurements start at process launch.

| Milestone | Median | p95 |
| --- | ---: | ---: |
| API ready | **16.4 ms** | 20.9 ms |
| First Pod completed | **60.5 ms** | 66.2 ms |

The first sample ends after the HTTP readiness response. The second includes that request, Pod creation and polling until completion. The test verifies the exit code and output. Bundle preparation took 31.3 ms separately.

## Reproduce the benchmark

```bash
bazel test //:benchmark --nocache_test_results --test_output=all
```

For the connected network profile, pass `--test_env=K8S_IR_NETWORK=rootless`. The numbers above use the default isolated mode. Bazel startup, Nix realization, TLS and cold filesystem caches are outside the measurement.

## Compare with K3s

Both control planes started with fresh state on tmpfs, answered an HTTPS readiness probe from kubectl and passed the same ConfigMap create, read, patch and delete checks. These are medians from three sequential runs on a Ryzen AI 9 HX 370.

| Metric | k8s-ir | K3s v1.34.1+k3s1 |
| --- | ---: | ---: |
| Time to HTTPS readiness | 79 ms | 3.54 s |
| Resident memory at readiness | 16.8 MiB | 340 MiB |
| Resident memory after settling | 24.6 MiB | 416 MiB |
| CPU for 2,000 ConfigMap reads | 230 ms | 1.92 s |
| CPU for 500 ConfigMap merge patches | 170 ms | 1.01 s |
| CPU over 10 quiet seconds | 0 ticks | 660 ms |
| Server CPU from launch through shutdown | 480 ms | 8.15 s |
| Database space allocated after patches | 84 KiB | 5.02 MiB |

Readiness includes certificate setup, client startup and K3s extraction. After the first API checks, the test waits five seconds and measures ten seconds without client requests. K3s used 180 to 1,030 ms of CPU during that interval. k8s-ir stayed below the 10 ms clock tick in all three runs.

The client then sends sequential requests over one warm HTTPS connection per server. It authenticates as an administrator with a bearer token on k8s-ir and a client certificate on K3s. Each patch writes a different value. The client checks every response. CPU time covers the server process tree, including background controllers, and excludes the client. The lifetime measurement includes both batches.

K3s runs with its agent and packaged add-ons disabled. It still provides more APIs and controllers than k8s-ir. This comparison measures a fresh control plane only. It does not measure application throughput or Pod startup on K3s.

```bash
bazel test --jobs=1 --runs_per_test=3 --nocache_test_results //tests/comparison:k3s
```

Each run writes a JSON report under `bazel-testlogs/tests/comparison/k3s/run_*/test.outputs/comparison.json`.

## Immich

The same [upload and Pod replacement test](immich.html) took **50.4 s** when each cluster unpacked its images. Two fresh clusters using prepared images took **26.2 s** and **26.0 s**. A warm Bazel invocation reused the result in **0.24 s**.

These runs used previously downloaded assets. The two fresh runs still installed the chart, migrated PostgreSQL and verified the image after both Pod replacements.

In a separate resource check, the complete test took 25.8 s. The k8s-ir server reached **35.5 MiB RSS**. The Linux scope containing Bazel, Flux and the application stack reached **2.80 GiB of anonymous memory**. The prepared Immich image store occupied 3.33 GiB on disk, shared across fresh runs.

## Immich with cached SQLite statements

With Immich running, k8s-ir checks for due probes every 200 ms. Reusing the six statements in that check removes repeated SQL compilation while keeping the same probe schedule.

| Cluster | CPU over 30 quiet seconds | Average CPU | Cluster and runtime PSS |
| --- | ---: | ---: | ---: |
| k8s-ir eBPF before caching | 1,410 ms | 47 mCPU | 34.7 MiB |
| k8s-ir eBPF with caching | 210 ms | 7 mCPU | 37.2 MiB |
| K3s from the earlier comparison | 1,100 ms | 37 mCPU | 625 MiB |

The cached eBPF row shows medians from three fresh guests. CPU ranged from 40 to 240 ms. The two baselines are single runs. In a separate rootless run, CPU fell from 1,530 to 330 ms. These measurements cover the cluster and runtime processes, excluding Immich and Flux.

## Immich Service routing before SQL caching

A separate experiment ran each configuration in a fresh two-vCPU, 8 GiB KVM guest. Flux deployed Immich 3.4.2 with inference disabled. The test uploaded one 16×16 PNG, waited 12 seconds, sampled memory and observed 30 seconds without client requests. After 50 warm-up reads, it fetched the original 1,000 times per batch over fresh HTTP connections and verified every response.

| Metric | k8s-ir rootless | k8s-ir eBPF | K3s |
| --- | ---: | ---: | ---: |
| Cluster and runtime memory (PSS) | 32 MiB | 35 MiB | 625 MiB |
| Immich and its dependencies (PSS) | 2,180 MiB | 2,169 MiB | 2,248 MiB |
| Flux (PSS) | 324 MiB | 327 MiB | 331 MiB |
| Cluster CPU over 30 quiet seconds | 1.54 s | 1.52 s | 1.10 s |
| Cluster CPU per 1,000 downloads | 0.32 s | 0.07 s | 0.06 s |
| Elapsed time per 1,000 downloads | 2.42 s | 1.82 s | 2.20 s |
| Cluster CPU across all 3,000 downloads | 0.97 s | 0.24 s | 0.45 s |

Each column covers one deployment. Per-batch results are medians. The three batches used 300–350 ms of cluster CPU with the [rootless proxy](networking.html), 60–110 ms with eBPF and 60–330 ms with K3s. The counters cover live cluster and runtime processes. They exclude Immich, Flux, clients and separate kernel threads. Kernel routing can charge CPU to the connecting process. K3s ran its agent, containerd and CoreDNS.

The two k8s-ir tests share a cached disk and boot independent copy-on-write guests. They require Linux amd64 with KVM access. The eBPF test verifies that the TCP peer matches the current Pod IP, including after replacement.

```bash
bazel test --jobs=1 --nocache_test_results --test_output=all //tests/immich:ebpf_vm //tests/immich:rootless_vm
```

## Result caching

With two jobs and prepared images, all 129 default tests passed in **213.7 s**. The warm repeat took **0.36 s** and launched no tests. The suite grows as packages discover new tests.

```bash
bazel test --jobs=2 --nocache_test_results //...
bazel test --jobs=2 //...
```

Read the executed count in the second summary. To time a new cluster for a specific target, add `--nocache_test_results`.

## PostgreSQL startup

For [application tests](fixtures.html), reusing the expanded database layers reduced the median time to verified SQL by 72% compared with running initdb and migrations each time. The first three rows use the same PostgreSQL 14 image and restored API checkpoint over seven serial runs each.

| Fixture | Median runner start to verified SQL |
| --- | ---: |
| Fresh initdb and schema | 1,004 ms |
| Extract cached volume archives each run | 439 ms |
| Reuse expanded volume layers | 282 ms |
| CloudNativePG 1.31 with PostgreSQL 17.6 | 4,316 ms |

The CloudNativePG row covers a different workload. Five serial runs restored the API with CRDs, generated credentials, started the controller, provisioned a database and verified a write and read. The other rows end at the first verified read. All timings exclude Bazel startup, image staging, checkpoint construction and shutdown.

```bash
tests/state/benchmark.sh 7
bazel test --jobs=1 --runs_per_test=5 --nocache_test_results \
  --test_output=all //tests/cnpg:operator
```

For CloudNativePG, take the median of the five `CNPG runner to verified SQL` lines.
