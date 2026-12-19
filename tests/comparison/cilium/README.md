# Cilium and k8s-ir

Run a single-node Pod-to-Service benchmark on Linux amd64 with KVM. Bazel prepares
an offline disk once. QEMU boots two fresh guests sequentially, each with a
private copy-on-write overlay, two vCPUs, 4 GiB RAM and no external network.

```bash
bazel test --jobs=2 --nocache_test_results --test_output=all //tests/comparison/cilium:benchmark
```

The first guest runs Cilium 1.20.6, its operator and Envoy on K3s v1.34.1+k3s1.
It uses native routing and kube-proxy replacement with Flannel, K3s network
policy and Hubble disabled. See [the chart values](values.yaml). The other
guest runs k8s-ir in eBPF mode. To reverse the order, add
`--test_env='BENCH_ORDER=ir cilium'`. Use a quiet host. The benchmark is manual
and exclusive. Always bypass cached test results when collecting new timings.

## Workload

Both guests run [the same static Go executable](probe.go) in a server Pod
and a fresh client Pod for each phase. Earlier clients remain idle. New
client IPs keep connection tracking from an earlier phase out of the next.
The client sends one HTTP/1.1 request at a time through the ClusterIP to
a single backend, opens a new connection for every request and verifies
the status and four-byte response body. Test commands travel over named pipes
on a guest volume. There is no client traffic over the management network.

The client binds distinct local TCP ports starting at 10001, below the
guest's ephemeral port range. This controls for source port reuse on both
stacks. In a separate trial with Linux choosing ephemeral ports, the Cilium
HTTP phase exceeded the ten-timeout cutoff in one batch. The reason remains
unconfirmed. The controlled measurements do not establish reliability with
automatic port selection.

| Phase | Checks before timing GET /public |
| --- | --- |
| Open | Both ports and both paths succeed |
| L4 | An ingress policy allows the client label on 8080, blocks direct access to 8081 and allows /private |
| HTTP | The same policy now requires GET /public, rejects /private with HTTP 403 and keeps 8081 blocked |

Each phase warms up with 300 requests and measures five batches of 2,000.
Count two-second timeouts without retrying. Unexpected HTTP responses,
other connection errors and more than ten timeouts in a batch fail the test.
Throughput is the number of verified responses divided by total wall time,
including timeouts. CPU is normalized by the number of verified responses.
The latency columns show the median of each batch percentile, including
timed-out attempts. This measures sequential
short-request performance. It excludes cluster boot and policy installation.
It does not measure saturation, persistent connections, TLS, DNS or routing
between nodes.

## Measured results

Two paired runs on a Ryzen AI 9 HX 370 used k8s-ir at `0369e20` and Linux
6.18.57. Cilium ran first in the first pair and second in the other.
Each row covers 20,000 measured requests with zero timeouts.

| Stack | Policy | Responses/s | p50 µs | p95 µs | Guest CPU ms/1,000 | Engine CPU ms/1,000 |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| k8s-ir | Open | 4,291 | 202 | 349 | 348.5 | 0 |
| Cilium | Open | 4,017 | 229 | 413 | 363 | 4 |
| k8s-ir | L4 | 4,752 | 194 | 267 | 324.5 | 0 |
| Cilium | L4 | 4,136 | 215 | 370 | 367.5 | 3 |
| k8s-ir | HTTP | 2,405 | 365 | 539 | 591.5 | 165 |
| Cilium | HTTP | 1,413 | 636 | 1,169 | 996 | 540.5 |

HTTP throughput ranged from 2,396 to 2,413 responses/s on k8s-ir and
1,410 to 1,416 on Cilium. Open and L4 throughput varied more. The phases
always ran in the same order, so the faster L4 result does not establish
that adding a policy improves throughput.

Median process PSS was 20.1 MiB for the k8s-ir server, 375.9 MiB for the
Cilium processes, and 980.9 MiB for Cilium, K3s and containerd together.
All three figures exclude the client and echo Pods. The server and Cilium
processes used 0 and 245 ms of measured CPU respectively over ten idle
seconds. The two stacks provide different capabilities.

Run `python3 report.py results/*.json` in this directory to summarize
the [recorded batches](results/).

## Counters

Guest CPU sums user, nice, system, IRQ, softirq and steal ticks from
`/proc/stat`. This includes the probes, the kernel, background work by the
cluster and any guest time lost to host scheduling. Engine CPU and
proportional set size (PSS)
cover the k8s-ir server or the Cilium processes including Envoy and the
operator. The K3s and containerd processes are reported separately in the JSON.
Kernel memory and BPF maps are outside process PSS. CPU time spent in eBPF can
be charged to a workload. A zero process delta means less than one measurable
tick. The guest counters have 10 ms resolution.

The memory snapshot and ten-second idle interval follow the HTTP warm-up.
Raw batches and guest logs are under
`bazel-testlogs/tests/comparison/cilium/benchmark/test.outputs/`. Save the
`ir.json` and `cilium.json` files before another run. [report.py](report.py)
accepts multiple result files. It pools elapsed and CPU time across runs
and takes the median across guests for latency, PSS and idle CPU.
