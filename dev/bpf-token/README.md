# Run Pods with BPF tokens

The server and Pods run as the calling Linux user. Each launch gets its own user namespace,
private mounts and delegated cgroup v2 subtree. The launcher passes a fresh BPF filesystem
context to the Rust helper over a socket. Only the helper needs root for BPF delegation.
The server uses libbpf to create a token in the namespace that owns that filesystem.
It attaches the Service and policy hooks to the empty `pods` child cgroup.

## Run on a disposable systemd runner

Use trusted code on a disposable Linux runner with passwordless sudo, systemd,
Python 3.12+, user namespaces, token-aware libbpf and kernel support for BPF tokens.
The Ubuntu GitHub Action builds the helper and provides its own libbpf.
On NixOS, use `nix-shell -p python3 cargo rustc gcc` for interactive launches.
Bazel tests use the project toolchain's Python interpreter.

```bash
cargo build --locked --jobs 2 --manifest-path dev/bpf-token/Cargo.toml
bazel test --jobs=2 --run_under="$PWD/dev/bpf-token/run" //:workloads //tests/network:gateway
```

For an existing prepared image store, run
`K8S_IR_IMAGES="$work/images" dev/bpf-token/run bazel-bin/k8s-ir`.
The wrapper uses sudo to create a transient systemd service as the caller with
`Delegate=yes`. Its broker invokes `sudo -n bpf-token delegate` once and exits.
The command sees UID 0 inside its namespace, mapped to your unprivileged host UID.
Use `K8S_IR_TOKEN_HELPER` to select an absolute path to a trusted build of the helper.

For Bazel tests with volume recipes, also wrap the build actions that run Pods.

```bash
bazel test --jobs=2 --run_under="$PWD/dev/bpf-token/run" \
  --define K8S_IR_BPF_LAUNCHER="$PWD/dev/bpf-token/run" //:volume_graph
```

## Verify delegation in a guest

The default `//tests/network:ebpf` test runs in a disposable Linux guest.
To exercise Berkeley Packet Filter (BPF) tokens, supply two trusted binaries from the same x86-64 Linux host.
Use the Nix toolchain for the guest. The checks require Python 3.12 or later and a kernel with BPF tokens and `NS_GET_ID`.
The guest checks passed on Linux 6.18 with libbpf 1.6.2.

```sh
cargo build --locked --jobs 1 --manifest-path dev/bpf-token/Cargo.toml
sandbox="$(timeout 30m bazel info install_base)/linux-sandbox"
timeout 30m bazel test --jobs=1 --repo_env=K8S_IR_TOOLCHAIN=nix \
  --nocache_test_results --test_output=all \
  --test_env=K8S_IR_BPF_TOKEN="$PWD/dev/bpf-token/target/debug/bpf-token" \
  --test_env=K8S_IR_LINUX_SANDBOX="$sandbox" //tests/network:ebpf
```

Disable test result reuse because Bazel tracks the paths of these binaries but does not track their contents.
The guest checks the exact token policy and attaches all seven hooks.
It checks that a sibling namespace cannot create or use the token.
A second process joins the original user namespace and uses the token.
The launcher then keeps one local server alive while two fresh sandboxes each run the Pod and Service traffic checks.

## Trust limits

Use only trusted jobs and images. Anyone who can replace the helper can execute code as root. Never install the helper with setuid or file capabilities.
The guest launcher runs the helper once per new BPF filesystem context.
The policy limits commands, map types, program types and attach types.
It cannot select a specific program or control group.
The launcher gives each branch a separate user and control group subtree.
It grants that user write access to `cgroup.procs` in the branch and its Pod subgroup.
Treat the disposable guest as the outer isolation boundary.
