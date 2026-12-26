Getting started | terminal

# Quickstart

Start a local cluster, inspect its node, and run a test against a separate, disposable server.

## Prerequisites

Use Linux on amd64 or arm64 with Bazel 9, LLVM 21 and Clang.
Install the system libraries listed in the repository README.
For Pods, review the [BPF token requirements](networking.html#delegate-pod-networking) before running privileged setup on a trusted disposable systemd machine.
The local development script uses `direnv`, `bgjob` and `localhttp`.
Bazel tests can run without those three tools.
On NixOS, Bazel selects Nix automatically. Elsewhere, pass `--repo_env=K8S_IR_TOOLCHAIN=nix` to use Nix or leave it unset to use system tools.

```bash
timeout 30m bazel build //:server //:kubectl
```

## Start a cluster

Review the repository’s `.envrc`, then allow it once from the repository root. It selects a project kubeconfig and puts the pinned kubectl on your PATH.

```bash
direnv allow
```

After your shell loads the environment, start the background job.

```bash
cargo build --locked --jobs 2 --manifest-path dev/bpf-token/Cargo.toml
./dev/start --token
```

The first launch builds the server and prepares the pinned image catalog. The script writes the loopback address to `.direnv/kubeconfig`.

> Use a trusted machine. The development server accepts anonymous requests from anyone who can reach its port.

## Inspect the node

```bash
kubectl config current-context
kubectl get --raw=/readyz
kubectl get nodes
kubectl get pods -A
```

The readiness endpoint returns `ok`. The cluster has one node named `local`. See [Running Pods](pods.html) for a complete manifest.

## Run an isolated test

```bash
timeout 30m bazel test --run_under="$PWD/dev/bpf-token/run" //:workloads --test_output=all
```

This test builds a local image, runs Jobs and checks the Pod logs. It starts its own server and leaves your development cluster alone.

## Stop the server

```bash
bgjob logs k8s-ir
bgjob stop k8s-ir
```

Run `./dev/start --token` again for an empty cluster. To keep objects between process launches, see [Persistent state](configuration.html#persistent-state).
