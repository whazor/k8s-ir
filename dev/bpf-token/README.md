# Check Pod networks under the Bazel Linux sandbox

## Rootless tests

Use the system toolchain on Linux with Python 3.12 or later and user namespaces enabled.
Run this command from the repository root.

```sh
timeout 30m bazel test --jobs=1 --nocache_test_results --test_output=all \
  --modify_execution_info=TestRunner=-no-sandbox --strategy=TestRunner=linux-sandbox \
  --sandbox_default_allow_network=false \
  --test_env=K8S_IR_OUTER_NET="$(readlink /proc/self/ns/net)" \
  --run_under="$PWD/dev/linux-sandbox" \
  //tests/network:rootless //tests/catalog:siblings //tests/runtime:workloads
```

The wrapper rejects a shared network namespace or any interface other than loopback.
If Bazel hides the control group filesystem, the wrapper mounts it read-only in a private namespace.

## Optional token test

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

Use only trusted guest code. Never install the helper with setuid or file capabilities.
The guest launcher runs the helper once per new BPF filesystem context.
The policy limits commands, map types, program types and attach types.
It cannot select a specific program or control group.
The launcher gives each branch a separate user and control group subtree.
It grants that user write access to `cgroup.procs` in the branch and its Pod subgroup.
Treat the disposable guest as the outer isolation boundary.
