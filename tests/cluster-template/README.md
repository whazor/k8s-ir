# Test a Flux change offline

Build the [BPF token helper](../../dev/bpf-token/README.md) on a trusted disposable runner before running native workload tests.

This fixture comes from [onedr0p/cluster-template at
1ce18b6](https://github.com/onedr0p/cluster-template/tree/1ce18b68389d27239113808b782c60659f6524c8/template/config/kubernetes)
under the [upstream MIT license](LICENSE). It uses a single node, an internal gateway,
a test domain, and no addons, deploy key, webhook or Cilium.

## Run the controller test

```bash
bazel test --run_under="$PWD/dev/bpf-token/run" //:gitops --test_output=all --nocache_test_results
```

The test starts a disposable k8s-ir cluster with eBPF. Source-controller,
source-watcher, kustomize-controller and helm-controller run as local
processes with its kubeconfig. The test bootstraps CRDs, a namespace,
a GitRepository and the root Kustomization with the template's sync patch.
Flux reads a local Git repository, splits out the echo ExternalArtifact,
and installs the home-operations echo chart from a loopback OCI endpoint.
The chart's own Deployment, Service, image and readiness probe run on k8s-ir.

| Git change | Expected result |
| --- | --- |
| Install echo | Both Kustomizations apply the commit, Helm reports Ready, the Pod is ready and the Service echoes the HTTP request. |
| Point the readiness probe at a missing named port | Helm reports a failed upgrade. The replacement Pod stays unready and gets an Unhealthy Event. The previous Pod still serves HTTP. |
| Remove the override | Flux applies the repair commit, Helm upgrades the release and the original Pod continues serving the Service. |

The failure case costs a deliberate ten-second Helm timeout. The test
checks the Git revision and HelmRelease generation to exclude stale success.
Each push requests source reconciliation without waiting for the polling interval.

The controller test selects the default namespace and the ArtifactGenerator.
It disables HTTPRoute, monitoring and the extra metrics port. It uses
plaintext test data, explicit timeouts and a local HTTP registry. Helm's
OpenAPI protobuf validation is disabled. Helm chart values validation remains
enabled. This test covers the GitOps path, excluding operator bootstrap,
SOPS decryption, ingress, DNS providers and node provisioning.

## Disconnected CI

Use Linux amd64 with unprivileged user namespaces, bridge/veth support,
OverlayFS and the project's Nix tools. Stage the dependencies once with
network access. Keep the Nix store, Bazel repositories and output base.

```bash
bazel build --config=local --jobs=2 //tests/cluster-template:gitops
```

The following command disables repository fetching.
Use the same Bazel version and output base in both steps.

```bash
bazel test --run_under="$PWD/dev/bpf-token/run" --config=local --jobs=2 --nofetch --nocache_test_results //:gitops
```

## Open the real echo Service

```bash
bgjob add k8s-ir-gitops -- bash -ec 'exec bazel run --run_under="$PWD/dev/bpf-token/run" --test_env=GITOPS_PORT="$(localhttp k8s-ir-gitops)" //tests/cluster-template:gitops'
```

Open [Echo](https://k8s-ir-gitops.localhost/) after the first HTTP check.
Browser mode keeps the successful installation running and skips the destructive
test phases. The loopback bridge forwards GET / to the Service ClusterIP.
Stop it with `bgjob stop k8s-ir-gitops`.

## Fast manifest check

`bazel test --run_under="$PWD/dev/bpf-token/run" //:flux` checks seven HelmRelease manifests across four namespaces
with `flux build ks`. It adds [a BusyBox page](http.yaml) to a temporary
copy of the fixture and checks Secret substitution through a client Pod.
This separate test runs without Flux controllers or Helm installation.
