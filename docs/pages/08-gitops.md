Testing | git

# GitOps with Flux

Exercise the path from a Git commit to a working Kubernetes Service using four local Flux controllers and an offline echo chart.

## Run the test

```bash
bazel test --run_under="$PWD/dev/bpf-token/run" //:gitops --nocache_test_results --test_output=all
```

The test starts a token-backed eBPF cluster, a Git server and a loopback OCI endpoint. It creates the CRDs and root Kustomization, then watches Flux apply the fixture in `tests/cluster-template`.

## Break and recover

1. **Install.** Flux applies the commit. The HelmRelease becomes Ready and the Service answers HTTP requests.
2. **Break the readiness probe.** A second commit points the probe at a missing port. Helm times out and the Service loses its ready backend.
3. **Revert.** Flux observes the repair commit, upgrades the release and restores traffic.

The test checks the exact Git revision and HelmRelease generation to rule out stale results. The failure step includes a deliberate ten-second timeout.

## Check rendered manifests

```bash
bazel test --run_under="$PWD/dev/bpf-token/run" //:flux
```

This smaller test builds the template with the Flux CLI and checks a BusyBox page over a Service. Use it when you only need to verify rendering, substitution and connectivity.

## Stage for offline use

```bash
bazel build --config=local --jobs=2 //tests/cluster-template:gitops
```

Keep the same Bazel output base and Nix store. On Linux with user namespaces and `ip` available, run with repository fetching disabled.

```bash
bazel test --run_under="$PWD/dev/bpf-token/run" --config=local --jobs=2 --nofetch --nocache_test_results //:gitops
```
