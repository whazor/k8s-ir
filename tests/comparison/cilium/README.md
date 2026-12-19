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

## Comparing CPU and memory

The resource test asks how much of a VM each stack uses to serve the same
traffic. Both VMs run the same client and echo Pods with the HTTP policy
active. After the HTTP warm-up, allow 20 seconds for startup work to settle.

1. Leave the client idle for 60 seconds.
2. Send 100 requests per second for 60 seconds. The client schedules requests
   against a monotonic clock and allows HTTP/1.1 connection reuse. It checks
   every status and body. A timeout, a missing response or a batch duration
   more than 100 ms from the target invalidates the run.

The windows include the kernel, network processing, runtime, control plane,
test Pods and measurement code. They exclude QEMU and host processes.
The four-byte echo response keeps application work small. The results apply
to this single-node workload and these configurations. K3s and Cilium provide
additional functionality.

**CPU** uses the change in user, nice, system, IRQ and softirq ticks from
the aggregate guest `/proc/stat` line. Divide by the tick rate and actual
elapsed seconds, then multiply by 1,000. One fully busy vCPU is 1,000 mCPU.
A 10 ms tick over a minute corresponds to about 0.17 mCPU. Idle, I/O wait
and time stolen by the hypervisor are excluded. The samples retain steal
ticks separately.

**Memory** uses Linux’s estimate of memory unavailable to new applications,
`MemTotal - MemAvailable` from `/proc/meminfo`. This includes kernel and
workload memory and discounts reclaimable cache. Take the median of 13
samples spaced five seconds apart per VM, then the median across VMs.
There is no subtraction for the base OS. Report the full range across VMs
alongside the median.

The first pair ran k8s-ir first. The second ran Cilium first. Each VM
verified 6,000 responses in the loaded minute with zero timeouts. With only
two runs per stack, the median is the midpoint of the two observations.

| Pair | Stack | Idle mCPU | 100 req/s mCPU | Idle MiB | 100 req/s MiB |
| --- | --- | ---: | ---: | ---: | ---: |
| First | k8s-ir | 1.5 | 98.0 | 284.3 | 285.0 |
| Second | k8s-ir | 1.3 | 101.8 | 294.0 | 282.7 |
| Median | k8s-ir | 1.4 | 99.9 | 289.2 | 283.9 |
| First | Cilium on K3s | 84.8 | 192.3 | 1,088.7 | 1,088.8 |
| Second | Cilium on K3s | 96.7 | 198.2 | 1,086.1 | 1,087.1 |
| Median | Cilium on K3s | 90.7 | 195.2 | 1,087.4 | 1,087.9 |

Run `python3 report.py results/resources/*.json` here to summarize the
[fixed-load measurements](results/resources/). Keep these separate from
the earlier [throughput measurements](results/) below.

## Throughput workload

Both guests run [the same static Go executable](probe.go) in a server Pod
and a fresh client Pod for each phase. Earlier clients remain idle. New
client IPs keep connection tracking from an earlier phase out of the next.
The client sends one HTTP/1.1 request at a time through the ClusterIP to
a single backend. For throughput it opens a new connection for every request and verifies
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
The HTTP phase runs the two resource windows between warm-up and the batches.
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
seconds. Including K3s and containerd brings the Cilium stack to 805 ms
over ten seconds (80.5 mCPU). The two stacks provide different capabilities.

The earlier runs also recorded whole-VM CPU for a shorter idle interval.
Over ten idle seconds the k8s-ir guests recorded 20 ms each (2 mCPU).
The Cilium guests recorded 1,270 and 840 ms (median 105.5 mCPU).

Run `python3 report.py results/*.json` in this directory to summarize
the [recorded batches](results/).

## Throughput counters

Guest CPU sums user, nice, system, IRQ, softirq and steal ticks from
`/proc/stat`. This includes the probes, the kernel, background work by the
cluster and any guest time lost to host scheduling. Engine CPU and
proportional set size (PSS)
cover the k8s-ir server or the Cilium processes including Envoy and the
operator. The K3s and containerd processes are reported separately in the JSON.
Kernel memory and BPF maps are outside process PSS. CPU time spent in eBPF can
be charged to a workload. A zero process delta means the counters recorded
no change at 10 ms resolution.

The diagnostic process PSS snapshot follows the HTTP warm-up.
Raw batches and guest logs are under
`bazel-testlogs/tests/comparison/cilium/benchmark/test.outputs/`. Save the
`ir.json` and `cilium.json` files before another run. [report.py](report.py)
accepts multiple result files. It pools elapsed and CPU time across runs
and takes the median across guests for latency and resource usage.
