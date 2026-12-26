# k8s-ir: vibe-coded kubernetes in LLVM IR

k8s-ir is a single-node Kubernetes implementation for local development and CI.
Start a fresh cluster for each test so parallel jobs can use the same resource
names and a failed run can't leave state behind for the next one.

## Why use it for tests?

- **Fast startup.** Before the eBPF migration, median time from server launch
  was **19.6 ms** to API readiness and **63.2 ms** to the first completed Pod.
- **Reuse images across fresh clusters.** Preparing images once cut the
  Immich upload and Pod replacement test from **50.4 s to about 26 s**.
  Each run still installed the chart and migrated PostgreSQL.
- **Skip unchanged tests.** A warm Bazel run reused **132 of 132** test
  results without starting any clusters.

### Cluster overhead with HTTP policy enabled

![Whole-VM usage with HTTP policy enabled. k8s-ir used 1.4 mCPU and 289 MiB at idle, 99.9 mCPU and 284 MiB at 100 requests per second. Cilium on K3s used 90.7 mCPU and 1,087 MiB at idle, 195.2 mCPU and 1,088 MiB at 100 requests per second.](docs/assets/cilium-overhead.svg)

Each stack ran in a fresh VM with two vCPUs and 4 GiB of RAM. We measured
one minute at idle and one minute at 100 verified HTTP requests per second.
Both metrics include the kernel, runtime, control plane and test Pods. Memory
is the guest's total RAM minus Linux's estimate of available RAM.

The chart shows medians from [two runs in opposite orders](tests/comparison/cilium/#comparing-cpu-and-memory).
The CPU bars share one scale and the memory bars share another. Both start at zero.

### Pod-to-Service throughput

![Requests per second for k8s-ir versus Cilium on K3s. No policy, 4,291 vs 4,017. L4 policy, 4,752 vs 4,136. HTTP policy, 2,405 vs 1,413.](docs/assets/cilium-throughput.svg)

With HTTP inspection, k8s-ir served **70% more requests per second** and used
**41% less guest CPU** per 1,000 responses (592 ms vs 996 ms).

Each stack handled 20,000 sequential requests per policy across two fresh
VMs, with a new TCP connection and distinct source port for each request.
A separate Cilium run with automatic port selection hit timeouts.
[See the setup and raw results.](tests/comparison/cilium/)

k8s-ir is written in LLVM IR and offers no safety guarantees. Use it for
trusted development and test workloads only. The [memory snapshot test](tests/memory/)
can resume a running API server in a rootless OCI container using CRIU.

Run `bazel run //docs:serve -- 8000` to browse the [documentation](http://127.0.0.1:8000).
See [docs/README.md](docs/README.md) to add a guide or build the static site.

## Run in GitHub Actions

Use a disposable Ubuntu amd64 runner. The Action downloads the matching
[release](https://github.com/whazor/k8s-ir/releases), prepares the
catalog, starts the server and exports `KUBECONFIG` for later steps. It
stops the server and removes the private cluster directory after the job.

```yaml
jobs:
  integration:
    runs-on: ubuntu-24.04
    steps:
      - uses: whazor/k8s-ir@main
        with:
          image: registry.k8s.io/e2e-test-images/busybox:1.37.0-1
      - run: |
          kubectl create deployment canary --image=registry.k8s.io/e2e-test-images/busybox:1.37.0-1 -- sleep 60
          kubectl wait --for=condition=Ready pod -l app=canary --timeout=45s
```

Omit `image` to prepare all pinned test images. The outputs are `url`,
`kubeconfig` and `images`. For the fastest setup, specify the single
image your test uses.
Use a trusted, disposable Ubuntu 24.04 amd64 runner with systemd and
passwordless sudo. Pin the Action to a reviewed commit in your workflow.
The Action checks the package checksum and extracts the archive or installs
the Debian package. It builds the Rust helper with Cargo and loads a
checksum-pinned, token-aware libbpf from the job directory.
On hosted runners it temporarily sets `kernel.apparmor_restrict_unprivileged_userns=0`
if needed and restores it after the job. Self-hosted runners must already
permit user namespaces. The loopback API allows anonymous requests.

The server runs as the runner user. A transient systemd service provides
a dedicated cgroup. The Rust helper runs once as root to authorize the BPF
filesystem for that user namespace. See [token setup](dev/bpf-token/README.md)
for the trust boundary and manual checks.

## Local development

Build on Linux amd64 or arm64. On Apple Silicon, use an arm64 Linux machine
in OrbStack. Keep the Bazel cache and image stores on the Linux filesystem.
The server uses system tools by default on conventional Linux distributions.
On NixOS, Bazel selects the Nix toolchain automatically.

Use Bazel 9, Bash, Python 3.11 or newer, LLVM 21, Clang and their development
headers. Install SQLite with ordered JSON aggregates, Jansson, OpenSSL,
libevent with OpenSSL, libbpf and Linux headers. Use crun and iproute2 for Pods.
Enable unprivileged user namespaces, OverlayFS, bridge and veth support.

On Alpine, install the following packages after you install a compatible Bazel launcher.

```sh
sudo apk add bash clang21 clang21-dev llvm21-dev llvm21 lld21 g++ linux-headers \
  libbpf-dev jansson-dev libevent-dev sqlite-dev busybox-static crun iproute2 \
  fuse3-dev python3 py3-yaml openssl-dev openssl zstd
timeout 30m bazel build //:server //:kubectl
timeout 30m bazel test //:smoke
```

The eBPF network and gateway tests need a static BusyBox with the
`httpd`, `ip` and `wget` applets. Alpine's standard static build omits `httpd`.
Set `--repo_env=K8S_IR_BUSYBOX=/absolute/path/to/busybox` for those tests.
The gateway compiler uses PyYAML. Block copy-on-write tests require FUSE 3.

To select Nix on another distribution, configure `<nixpkgs>` and pass
`--repo_env=K8S_IR_TOOLCHAIN=nix`. The Nix importer fixture, Debian package
tools, browser tests and virtual machine fixtures still use Nix.
The packaged GitHub Action, Flux and Immich fixtures, and the QEMU network
tests still target amd64.

On a trusted disposable systemd runner, build the [token helper](dev/bpf-token/README.md)
then run `direnv allow` once. Run `./dev/start --token` to start the `k8s-ir` background
job with the pinned image catalog. To select a private catalog, set
`K8S_IR_IMAGES` to its absolute path. Direnv selects the project kubeconfig
and adds the pinned kubectl to PATH. The job updates the loopback port on each start.

```bash
kubectl config current-context
kubectl get nodes
kubectl get pods -A
bgjob logs k8s-ir
```

The health check is at https://k8s-ir.localhost/readyz. Use
`bgjob stop k8s-ir` to stop the cluster. Once it exits, `./dev/start --token`
starts a fresh one. This development profile allows anonymous access.

## Bazel workload tests

For the workload examples below, build the [token helper](dev/bpf-token/README.md).
On a disposable systemd test runner you can put these options in your personal Bazel
configuration for this project and use `--config=pods` with workload tests.
Substitute the absolute path to this checkout.

```text
test:pods --run_under=/path/to/k8s-ir/dev/bpf-token/run
build:pods --define=K8S_IR_BPF_LAUNCHER=/path/to/k8s-ir/dev/bpf-token/run
```

## Optional Nix image example

Use Bazel 9.3.2 and Nix with `<nixpkgs>` configured. Rootless workloads
require unprivileged user namespaces and mount support. Run this on a trusted
development machine. Anyone with access to the loopback port can modify state
and start the prepared workload. The example enables neither authentication nor resource quotas.

```bash
bazel build //:server
work="$(mktemp -d)"
image="$(bazel run //:prepare -- "$work/bundle")"
K8S_IR_BUNDLE="$work/bundle" K8S_IR_UNIT=k8s-ir-hello.service dev/bpf-token/run bazel-bin/k8s-ir 18891 &

kubectl --server=http://127.0.0.1:18891 create --validate=false -f - <<EOF_POD
apiVersion: v1
kind: Pod
metadata:
  name: hello
spec:
  restartPolicy: Never
  containers:
    - name: hello
      image: $image
EOF_POD

kubectl --server=http://127.0.0.1:18891 get pods -o jsonpath='{.items[0].status.phase}'
sudo systemctl stop k8s-ir-hello.service
```

The example writes Hello World to the server's stderr. The Pod transitions
from Pending to Succeeded or Failed. The command above reads a single sample.
Omit the port for an OS-assigned port. The first stdout line is the bound URL.
Without a bundle or catalog, the API still starts and Pods remain Pending.

For your own trusted image, run
`bazel run //:prepare -- /nix/store/<hash>-nix-image-example.tar "$work/other"`.
The second path must be new. Use the returned image reference in the Pod and
point `K8S_IR_BUNDLE` at that directory. Keep the Nix closure rooted while using it.

## Run with the offline test image catalog

The conformance runner uses pinned native Linux images from registry.k8s.io.
To start the same runtime manually, prepare a fresh private directory per
cluster. This requires user namespaces, OverlayFS and [eBPF delegation](#networking). Use a disposable development environment. Anyone
with API access can supply commands to these containers by default.

```bash
bazel build //:server
work="$(mktemp -d)"
bazel run //tools/oci:prepare -- "$work/images"
K8S_IR_IMAGES="$work/images" dev/bpf-token/run bazel-bin/k8s-ir
```

Use the exact keys in `$work/images/catalog.json`, including the registry
and tag, for example `registry.k8s.io/e2e-test-images/busybox:1.37.0-1`.
Prepare and run as the same user. Root works with its own catalog. Using
`sudo` only for the server can leave it unable to write the runner's private
catalog after entering the user namespace. Keep the parent path accessible.

Each container
gets its own OverlayFS layer backed by a 128 MiB tmpfs. Siblings share the
Pod IP and disk-backed emptyDir directories. The catalog supports command
and argument overrides, environment expansion, ConfigMap, Secret and
Downward API projections, and per-container logs. Use a container name in
log requests for multi-container Pods. The combined stdout and stderr
capture is limited to 4 MiB per container and disappears on Pod deletion.

## Local Bazel images

The examples use `manual` to keep local fixtures out of wildcard builds.
Run `bazel test --config=pods //tests/runtime:local_image` to exercise a compressed image with a Job.

Import a Linux Open Container Initiative image from a config and layer blobs.
List the layers from base to application. The importer accepts plain tar, gzip
and Zstandard. Use a numeric image user and the host architecture.

```starlark
load("//build:state.bzl", "k8s_local_image", "k8s_test")

k8s_local_image(
    name = "web",
    tags = ["manual"],
    ref = "local/web:dev",
    config = ":config.json",
    layers = [":base.tar.gz", ":app.tar.zst"],
)

k8s_test(name = "web_test", src = "check.py", local_images = [":web"], tags = ["manual"])
```

For a `rules_img` manifest, put this adapter in a consumer `.bzl` file.
It uses the consumer's version of the provider.

```starlark
load("@rules_img//img:providers.bzl", "ImageManifestInfo")
load("@k8s-ir//build:state.bzl", "rules_img_adapter")

local_image = rules_img_adapter(ImageManifestInfo)
```

Call `local_image(name = "web", image = ":manifest", ref = "local/web:dev", tags = ["manual"])`
in the consumer's BUILD file. Supply one platform and all layer blobs.
Use eager base layers. Shallow manifests and compact-only layers have no local blobs.

Bazel caches one store per image. Each cluster gets private scratch space and
shares the immutable image directories. Bazel can normalize file permissions
in directory outputs. Use the repository snapshot path for exact Unix modes.
For a trusted Linux executable, use `k8s_native_image` to include its loader
and libraries. This rule runs the host's `ldd`.

To start a private cluster with the example image, run these commands.
Append more store paths to the restore command to combine images.

```sh
timeout 30m bazel build //:server //tests/cluster-template:local_echo
work="$(mktemp -d)"
python3 build/cluster.py --restore "$work/images" bazel-bin/tests/cluster-template/local_echo.store
K8S_IR_IMAGES="$work/images" dev/bpf-token/run bazel-bin/k8s-ir
```

Use `local/echo:busybox` in the Pod. Keep the Bazel outputs available for the
life of the cluster. Never start the server with a Bazel output as its writable store.

## Local HTTPS gateway

Compile selected version 1 HTTPRoute documents into a table for one listener.
Supply only HTTPRoute documents. Specify the exact parent namespace, Gateway
and section. Route changes require a new table and a server restart.
They do not require a new server binary.

```starlark
load("//build:gateway.bzl", "k8s_gateway")

k8s_gateway(
    name = "routes",
    tags = ["manual"],
    srcs = ["routes.yaml"],
    listener = "envoy-gateway-system/dev-gateway/https-localhost",
    upstream_tls = {"default/secure:443": "web.default.svc"},
)
```

The listener uses a separate certificate and key. Supply absolute file paths at
runtime. For each HTTPS backend, specify the certificate hostname in
`upstream_tls` and supply the trusted certificate authority bundle.
Other backends use plain HTTP. Set `version_header = "Example-Version"`
to forward a custom application version header. The compiler does not read BackendTLSPolicy.

```sh
timeout 30m bazel build //:server //tests/network:routes
K8S_IR_NETWORK=ebpf K8S_IR_IMAGES="$work/images" \
K8S_IR_GATEWAY_ROUTES="$PWD/bazel-bin/tests/network/routes.json" \
K8S_IR_GATEWAY_CERT="$PWD/localhost.crt" K8S_IR_GATEWAY_KEY="$PWD/localhost.key" \
K8S_IR_GATEWAY_CA="$PWD/backend-ca.crt" K8S_IR_GATEWAY_PORT=8443 dev/bpf-token/run bazel-bin/k8s-ir
```

The first output line gives the API address. The second gives the gateway
address on loopback. Omit the port for automatic allocation. Use a client
that sends the route hostname in both the TLS handshake and the Host header.

The gateway supports HTTP/1.1 with exact hostnames, exact paths and the
longest path prefix at a segment boundary. It resolves the current IPv4
Service address for each request. Each rule selects one TCP Service in the
route namespace. The compiler rejects filters, header matches, regex paths,
cross-namespace backends and ambiguous routes. It does not enforce Gateway
attachment policy. Select trusted routes explicitly.

The gateway shares the Pod cgroup for upstream sockets. Policies that require a Pod identity block gateway traffic. The proxy buffers requests up to 1 MiB and responses
up to 16 MiB. It forwards selected application headers and one value per header.
It rejects encoded paths, segments starting with a dot and repeated slashes. It does not support
client certificates, streaming, upgrades, HTTP/2 or gRPC.

Run `timeout 30m bazel test --config=pods //tests/network:gateway` for a complete example
with temporary certificates and real HTTP and HTTPS Pods.

## Networking

Every Pod uses eBPF. The API can run without an image source or networking.
Setting `K8S_IR_IMAGES` or `K8S_IR_BUNDLE` enables eBPF automatically.
`K8S_IR_NETWORK=ebpf` also enables it explicitly. Remove any older mode
setting and configure delegation before starting workloads.

On a trusted disposable systemd runner, build the [Rust helper](dev/bpf-token/README.md)
once and launch a server with a prepared image catalog.

```bash
cargo build --locked --jobs 2 --manifest-path dev/bpf-token/Cargo.toml
K8S_IR_IMAGES="$work/images" dev/bpf-token/run bazel-bin/k8s-ir
```

Linux needs bridge and veth support. Prepare a fresh
bundle for `network.json` and the private resolver configuration. Keep it at
the same path. The API socket stays on the caller's loopback. A new cluster
network namespace contains the bridge, DNS responder and Service addresses.
The launcher runs the configured `ip` in batch mode to configure links.
No host interface, route or firewall changes are needed.

Connected Pods receive both IPv4 (`10.42.0.0/24`) and IPv6 (`fd42::/64`) addresses.
Services default to IPv4. Set `spec.ipFamilyPolicy: RequireDualStack` for both
families or `spec.ipFamilies: [IPv6]` for IPv6 only. ClusterIPs come from
`10.43.0.0/24` and `fd43::/64`. A Service selects Pods in its own namespace
and exposes up to eight TCP or UDP ports with numeric or named targets. The resolver at
`10.42.0.1` answers UDP and TCP queries for Service names such as `web`,
`web.default` and `web.default.svc.cluster.local`. Bare names use the
source Pod's namespace. The BPF map supports up to 64
backends per port. The OCI catalog routes to ready backends. The single-image bundle uses running processes.
The eBPF hooks rewrite the destination directly so the backend sees the Pod's address.

The easiest way to exercise eBPF is `bazel test //tests/network:ebpf`.
This boots a disposable Linux guest under QEMU with no external network.
For direct use in a trusted test VM, set `K8S_IR_NETWORK=ebpf` and
`K8S_IR_CGROUP` to the absolute path of an existing empty cgroup v2
subtree reserved for this instance. The launcher needs permission to
create network namespaces, load BPF, attach the program and move its
children into that cgroup. The server owns the link and map and releases
them on exit. A failed setup aborts startup. Use a dedicated VM for this
privileged mode. The development API allows anonymous callers by default.

[Kubernetes NetworkPolicy and Cilium policies](docs/pages/05-policies.md)
can restrict Pod traffic by labels and ports. Cilium also supports DNS rules
and IPv4 HTTP inspection. External TCP requires
explicit operator configuration. Run `bazel test --jobs=2 //tests/cilium:all_policies`
for the upstream and Biohazard fixtures. Host ingress, external IPv6 and
SCTP remain unsupported. Use trusted test workloads.

## Test GitOps changes

Run `bazel test --run_under="$PWD/dev/bpf-token/run" //:gitops --nocache_test_results --test_output=all` to watch
Flux install the real echo chart, fail an upgrade with a bad readiness
probe, and recover after a Git revert. See the [cluster-template fixture](tests/cluster-template/)
for the upstream reference, offline staging and browser commands.

For a multi-service example, [the Immich test](tests/immich/) uploads a PNG,
replaces PostgreSQL and the Immich server in turn, then signs in and reads
the original after each replacement. Run it explicitly with `bazel test --config=pods //:immich`.

## Cache integration test setup

On Apple Silicon, the [experimental local monitor](dev/hvf/README.md) can resume a whole Linux guest.
Use its benchmark to keep a local service alive while each test restores a fresh copy.
On Linux, use the [process fixture](tests/process/README.md) to restore a stopped child with a persistent Bazel worker.

Follow [Reusable Bazel fixtures](docs/pages/07a-fixtures.md) to share a migrated
PostgreSQL volume across tests and give each branch its own writable copy.

Run `bazel test --config=pods //:state_graph --nocache_test_results` to [combine a live API
checkpoint with cached PostgreSQL volumes](tests/state/). Each branch starts
a private Pod. Run `tests/state/benchmark.sh` to measure time to the first
verified SQL read with fresh and cached databases.

Run `bazel test --config=pods --jobs=2 --nocache_test_results //tests/cnpg:operator` to
[bootstrap PostgreSQL with CloudNativePG](tests/cnpg/) and verify SQL.
Run `bazel test --config=pods --jobs=2 --nocache_test_results //:process_graph` to
[resume a checkpointed child process in two Pods](tests/process/).

Run `bazel test //:memory_graph --nocache_test_results --test_output=all`
twice to [branch tests from a running API server](tests/memory/).
The second run reuses both checkpoints and restores a private copy for each test.

[The PostgreSQL volume graph](tests/volume/) demonstrates cacheable volume
operations and isolated branches. Run `bazel test --config=pods //:volume_graph --nocache_test_results`
twice to exercise the same database snapshots with fresh test Pods.
Use `bazel test --config=pods //:volume_sizes --nocache_test_results --test_output=all` to
measure OverlayFS copy-up and compare PostgreSQL WAL segment sizes.

### Reuse the cluster in a Bazel test

Add a `*_test.py` file to [tests/api](tests/api/BUILD.bazel) for a bare
server, [tests/runtime](tests/runtime/BUILD.bazel) for local and Nix images,
or [tests/catalog](tests/catalog/BUILD.bazel) for HTTPS and the shared OCI
snapshot. Bazel gives each file a separate cluster and cache entry.
For example, run `tests/catalog/example_test.py` with
`bazel test --config=pods //tests/catalog:example`. The existing `//tests:catalog` suite
picks it up automatically.

For a fixture with its own inputs, declare the test in its directory's
`BUILD.bazel`.

```starlark
load("//build:state.bzl", "k8s_test")

k8s_test(
    name = "my_api_test",
    src = "check.py",
    snapshot = "@conformance_images",
    users = ["system:admin", "reader"],
    data = ["manifest.yaml"],
    args = ["$(location manifest.yaml)"],
)
```

To start from existing state, set `parent` to a [`k8s_checkpoint`](tests/state/BUILD.bazel)
target and declare images and volumes on that checkpoint. Each test restores a private copy.

Without `parent`, the [test rule](build/k8s_ir.bzl) starts a fresh server on a random loopback
port, waits for `/readyz`, runs the Python script or executable, and stops
the server. The child receives `KUBECONFIG`, `KUBECTL` (absolute executable
path), `K8S_IR_URL`, `K8S_IR_PID` and an isolated home. Declare any additional
tools in `data` and expose their locations through `env` or `args`.

Each container gets a private writable layer over its prepared OCI image.
Setting `users` enables HTTPS and creates a token per user, with the first user active.
Use `tls = True` alone for anonymous HTTPS. Other image sources are
`nix_image = "@hello//:image"` or a raw catalog with both `images` and
`layers`, as in [GitOps](tests/cluster-template/BUILD.bazel).

Use `volumes` to seed claims from a cached Pod operation. Run
`bazel test --config=pods //tests/volume:branches` to check that writes and deletions
in one claim leave a second copy untouched. Tests that restart the server
themselves, such as persistence and the benchmark, use `k8s_ir_process_test`.

## Measure and test

```bash
bazel test //:smoke //tests/network:ebpf
bazel test --run_under="$PWD/dev/bpf-token/run" --nocache_test_results --test_output=all //:benchmark
bazel query 'tests(//:conformance)'
bazel test --config=pods //tests/conformance:apps_daemon_set_385
bazel test --config=pods --jobs=2 //:conformance
```

The benchmark reports bundle preparation separately. It launches 50 new
processes with empty databases, calls HTTP /readyz, creates a Pod, polls its
status and verifies the exit code and output. Both reported percentiles start
at process launch. The second includes the readiness request and polling.
Bazel, Nix realization, bundle preparation, TLS and cold filesystem caches
are outside the timed process measurements.

| Target | What it exercises |
| --- | --- |
| `//:gitops` | Local Git, OCI, four Flux controllers, chart installation, readiness failure and recovery |
| `//:immich` | Flux, Immich, Dragonfly and PostgreSQL with local claims and Pod replacement, manual |
| `//tests:controller_api` | Dry-run apply, custom status, field removal and metadata-only Secret watches |
| `//:flux` | [Offline cluster-template fixture](tests/cluster-template/) with Flux builds, Secret substitution and HTTP through a Service |
| `//tests/abi` | Generated C bindings, aggregate and callback ABI, invalid IR rejection and inlining |
| `//tests/network:dual_stack` | IPv4 and IPv6 TCP and UDP Services, DNS, EndpointSlices and NetworkPolicy in a VM |
| `//tests/network:ebpf` | Pod TCP, Service routing, DNS, selector changes and deletion in a disposable Linux VM |
| `//:persistence` | Single-writer exclusion, identity, revision and deletion across restarts |
| `//:workloads` | Deployment, ReplicaSet, scaling, child replacement, Job completion and cleanup |
| `//:access` | TLS bearer authentication and resource, namespace and verb restrictions |
| `//tests/comparison:k3s` | Isolated control-plane comparison with upstream K3s, manual |
| `//:smoke` | kubectl, JSON CRUD, validation, conflicts and namespace cleanup |
| `//:runtime` | nix-snapshotter archive, rootless crun, Pod watch through exit and deletion, unavailable image |
| `//tests:catalog` | Shared network and volumes, private container filesystems, log selection and UID mapping |
| `//:upstream` | Focused upstream conformance cases over HTTPS including concurrent watches and container execution |
| `//tests:volumes` | All 74 upstream common/storage cases, manual |
| `//:conformance` | All 424 v1.34.1 cases selected by the Conformance tag, manual and currently failing |
| `//:benchmark` | Fresh process to readiness and first completed Pod, manual |

Bazel discovers the 424 cases from the pinned e2e binary. Each target name
uses the upstream source path and line number. For example,
`apps_daemon_set_385` runs the rolling-update case in `apps/daemon_set.go:385`.
Use `bazel query 'attr(env, "Daemon set", tests(//:conformance))'` to find
cases by title. Logs are under `bazel-testlogs/tests/conformance/<target>/test.log`.

The focused suites, including `//:upstream` and `//tests:volumes`, reuse the
same test targets and cached results. The image repository extracts the
pinned OCI layers once. Each local test starts a fresh server with its own
database, TLS credentials and kubeconfig. Each container mounts its image
with a private OverlayFS upper layer. A successful target requires the
exact selected spec to pass in the upstream JUnit report. A runtime skip
fails the target. Use `--nocache_test_results` for a fresh run.

Full conformance requires all 424 cases to pass. The rollback case
`//tests/conformance:apps_daemon_set_443` requires at least two schedulable
nodes. The server currently runs a single node. The ReplicationController
lifecycle case `//tests/conformance:apps_rc_114` can also fail. Its Nginx
image starts as root and tries to change ownership to UID 100. The
single-UID mapping rejects that operation, so the Pods can briefly report
Ready and then exit. A readiness change between a status read and write
can cause an HTTP 409 conflict.

## Compare with K3s

Run `bazel test --nocache_test_results --test_output=all //tests/comparison:k3s`.
The manual test runs the pinned v1.34.1+k3s1 binary only inside a disposable
Bubblewrap sandbox with its own network, filesystem and kubeconfig. It runs
both control planes sequentially, records their discovery lists and verifies
the same ConfigMap create, get, patch and delete operations. See
`bazel-testlogs/tests/comparison/k3s/test.outputs/comparison.json`.

The comparison times one launch per server through the first successful
HTTPS kubectl readiness probe. It includes certificate generation, disk-backed
SQLite on tmpfs and client startup. K3s unpacks its distribution and starts
with the agent and packaged add-ons disabled. The native API has fewer
controllers and a simpler readiness check. This measures a development
scenario only. Discovery measures advertised resources, not semantic parity.

The JSON report samples the server process tree at readiness, after the
ConfigMap checks and after a quiet interval. RSS counts shared pages in
each process. PSS apportions them among users. After five seconds to
settle, the test measures CPU time over ten seconds without client requests.
The live CPU counters use Linux clock ticks. Lifetime CPU includes startup
and shutdown and excludes clients and the external certificate generator.
After the idle sample, `api_batches` reports server CPU and elapsed milliseconds
for 2,000 reads and 500 merge patches of a ConfigMap. Each server uses one
warmed HTTPS connection with its own admin credentials. The client sends
requests sequentially and checks the value in every response.
Storage uses allocated tmpfs blocks. The K3s data directory includes extracted
binaries, so compare `database_kib` separately from `state_kib`.

## Repository layout

In packages using [`ir_package`](build/ir.bzl), Bazel discovers local
`*.ll` and `*.sql` files and compiles each IR module separately.
The [root package list](BUILD.bazel) sets schema initialization order.
The server entry point, eBPF program and generated bindings have their own rules.

The [`sqlite_program` rule](build/sqlite.bzl) generates LLVM storage for
prepared statements and runners for SQL scripts. When Bazel links the server,
it runs `--check-sql` against an in-memory database with the server's schema
and custom functions. Each live server prepares shared statements
at startup and the scripts on first use. Later requests and timer ticks reuse
the handles on that connection. Run `bazel test //tests/sqlite` to check reuse,
rollback and retry.

| Package | Responsibility |
| --- | --- |
| `cmd/server` | Loopback listener, request lifecycle and process startup |
| `pkg/apiserver` | Native URI routing, TLS, API discovery and object operations |
| `pkg/auth` | Bearer authentication and Role or ClusterRole rule lookup |
| `pkg/storage` | SQLite schema, transactions and prepared statement reuse |
| `pkg/controllers` | Native replica reconciliation and storage queries |
| `pkg/runtime` | Rootless crun process launch, reaping and Pod status |
| `pkg/network` | Namespace setup, Service address allocation, DNS, HTTPS gateway and eBPF program |
| `pkg/policy` | Policy admission, identity and port decisions, DNS grants and HTTP/TLS inspection |
| `pkg/watch` | Watch streams, selectors and bounded event history |
| `pkg/linux`, `tools/bindgen` | [Header imports and C wrapper generation](tools/bindgen/README.md) |
| `images`, `tools/nix`, `tools/oci` | Sample Nix image, bundle preparation and pinned OCI catalog |
| `build`, `tests` | Bazel rules, toolchain selection and verification |

The server links handwritten LLVM IR, Clang-compiled policy modules, generated
C bindings and embedded SQL. SQLite implements parts of admission, object mutation,
authorization queries and status changes. The executable uses libevent,
OpenSSL, SQLite, libbpf and crun. Python runs build, preparation and test tooling.
Kubernetes, kubectl and K3s are outside the server dependency graph.

## Server options

* `K8S_IR_DB` selects a local SQLite file for persistent objects, ownership
  and resource versions. Use an absolute path in a private directory.
  A second writer fails to start. Old connection state, watch history and
  PIDs are discarded. Interrupted containers are marked failed on restart.
  Secrets are stored in plaintext.
* `K8S_IR_CERT` and `K8S_IR_KEY` select a self-signed PEM certificate and key.
  Use absolute paths. The public certificate is published in each namespace.
* `K8S_IR_TOKENS` enables TLS-only bearer authentication using a JSON object
  mapping nonempty tokens to usernames. Reserve `system:admin` for a bootstrap
  administrator. Only this user can manage permissions. Other users need
  explicit grants via User subjects in RoleBindings or ClusterRoleBindings.
  This experimental subset omits groups, service account tokens, impersonation
  and full admission policy. The readiness endpoint is public.
* `K8S_IR_BUNDLE` selects a prepared Nix image as described above.
* `K8S_IR_IMAGES` selects a prepared OCI catalog and is mutually exclusive
  with `K8S_IR_BUNDLE`.

## Current limits

The server implements a subset of core/v1, apps/v1, batch/v1, coordination
and RBAC JSON APIs. Use manifest creation with validation disabled. Protobuf decoding, OpenAPI and admission are partial. Apply accepts JSON
bodies with the apply-patch media type. For custom resource specs the server
tracks omitted fields per manager in memory. It lacks managedFields,
ownership conflicts, schema-aware list merging and complete finalization. Supported watches share 512 changes and 256 stream slots.
Selectors support one simple label requirement and metadata.name.

Deployments retain one previous ReplicaSet during a rolling update. Ready
replacements advance the rollout within the surge and unavailability budgets.
Reverting to the retained template reuses its Pods. `Recreate` replaces
the ReplicaSet immediately. Completed rollouts keep no revision history.
The single-node controllers support up to 64 replicas per parent and
single-completion Jobs. Scheduling assigns Pods to local. There is no
multi-node control plane, CNI plugin interface, persistent volume manager or
kubelet protocol.
The Node and kubernetes Service are bootstrapped records.

`images/hello.nix` uses nix-snapshotter's nix2container. The preparer checks
OCI descriptors and consumes a single native Linux layer with the nix-closure
annotation. It mounts realized store paths read-only. This Nix bundle mode
supports one preselected image, one container and the image entrypoint.
The catalog mode supports up to 32 containers per standalone Pod. It maps
one UID and GID per container, with limited security context support.
Memory-backed emptyDir mounts are private to each container. Registry pulls
at runtime, live snapshotter RPC, CRI and the complete containerd lifecycle
remain unimplemented. Catalog Pods support readiness and liveness probes.
Readiness failures emit `Unhealthy` Warning Events. Repeated failures
increment the same Event's count for each Pod UID and container.
Check the Ready condition separately from the Running phase.

Bazel pins kubectl, e2e.test and the comparison binary by SHA-256. The system
toolchain uses host libraries and tools. The optional Nix toolchain uses the
configured Nixpkgs. Actions that need Linux namespaces run locally.

## License

k8s-ir is licensed under the [Apache License 2.0](LICENSE) unless a file or
directory specifies different terms.

The [eBPF program](pkg/network/kernel.c), its [LLVM IR](pkg/network/connect4.ll)
and the [shared policy header](pkg/policy/wire.h) are available under either
Apache-2.0 or [GPL-2.0-only](LICENSES/GPL-2.0-only.txt). The eBPF object built
by this project uses the GPL option and declares `GPL` to the Linux kernel.

Upstream code and fixtures retain their own licenses. The conformance suite
runs the [Kubernetes test binary](https://github.com/kubernetes/kubernetes/blob/v1.34.1/LICENSE).
The [Cilium tests](tests/cilium/README.md) fetch policy manifests and extract
Apache-2.0 expectation callbacks credited to the Authors of Cilium. The
[cluster-template fixture](tests/cluster-template/README.md) retains its
[MIT license](tests/cluster-template/LICENSE).
