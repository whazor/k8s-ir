# Immich on k8s-ir

Build the [BPF token helper](../../dev/bpf-token/README.md) on a trusted disposable runner before running native workload tests.

Run `bazel test --run_under="$PWD/dev/bpf-token/run" //:immich --nocache_test_results --test_output=all` on a
Linux amd64 host with BPF token support. Bazel stages about 1.1 GB of
compressed images and expands them once in `@immich_images`. Each container
gets a private OverlayFS layer over its image. Every fresh cluster starts
with empty claims, so the test still runs the database migration. Omit
`--nocache_test_results` to reuse a passing result as well.

To verify offline execution, stage once with network access and then run
with repository fetching disabled, using the same Bazel output base.

```sh
bazel build --config=local --jobs=2 //tests/immich:immich_stack
bazel test --run_under="$PWD/dev/bpf-token/run" --config=local --jobs=2 --nofetch --nocache_test_results //:immich
```

[The test](immich_test.py) seeds two namespaces and disposable Secrets.
It pushes the [HelmRelease](helmrelease.yaml), [dependencies](dependencies.yaml)
and a local OCIRepository to Git. Flux controllers run as local processes
against the private k8s-ir API. The test checks the applied Git revision and
Helm readiness, calls both Immich Services, creates an admin and uploads a
generated PNG. After deleting the PostgreSQL Pod it waits for a new Ready
UID, signs in again and compares the original bytes. It repeats that check
after replacing the Immich server Pod. Credentials are generated per run.

## Measure Service routing

On Linux amd64 with access to `/dev/kvm`, run the manual eBPF target.

```sh
bazel test --jobs=1 --nocache_test_results --test_output=all \
  //tests/immich:ebpf_vm
```

The test boots a two-vCPU, 8 GiB guest with a private copy-on-write layer
over the same cached disk. QEMU exposes no host network or shared directories.
The guest attaches the connect hook to its own cgroup. The test
checks the actual TCP peer against the Ready Pod IP after each replacement.
The guest reports process memory, CPU over 30 seconds without downloads and
three batches of 1,000 verified downloads. See the [benchmark notes](../../docs/pages/11-benchmarks.md).

## Fixture choices

The [Kubesearch example](https://kubesearch.dev/hr/ghcr.io-bjw-s-labs-charts-app-template-immich)
supplied the values for Immich 3.4.2. The external chart reference is pinned
here to bjw-s app-template 5.4.0. Helm checks the chart schema. OpenAPI
validation is disabled because k8s-ir lacks the protobuf v2 endpoint.

Single-replica PostgreSQL with VectorChord and Dragonfly run in dbms.
The shared media library, PostgreSQL data and ML cache use k8s-ir-local
filesystem claims. Each claim UID gets a private directory on the single
test node. Deleting a claim retires its PV and reclaims storage after
the last mount is released. Capacity and access modes are descriptive.
Storage lasts for the test cluster's lifetime. This covers Pod replacement,
without testing a node restart, CSI, Ceph, NFS or database failover.

The ML process must answer /ping. Inference and model downloads are disabled.
The fixture omits GPU mounts, external routing, policy enforcement, monitoring
and secret reload controllers. No public endpoint or user library is needed.
