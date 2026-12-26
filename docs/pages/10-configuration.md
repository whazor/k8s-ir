Reference | config

# Configuration

Set environment variables before starting the server. Pass a port as the first argument or omit it to let the OS choose a loopback port.

## Server startup

```bash
bazel build //:server
bazel-bin/k8s-ir
```

Read the bound URL from the first line of stdout. Without an image source the API works, but Pods stay Pending. Press Ctrl+C to stop the server.

## Images and networking

| Variable | Meaning |
| --- | --- |
| `K8S_IR_BUNDLE` | Path to one prepared Nix image bundle |
| `K8S_IR_IMAGES` | Path to a prepared OCI catalog directory |
| `K8S_IR_NETWORK` | Only `ebpf` is accepted. Automatic with either image source |
| `K8S_IR_CGROUP` | Absolute path to a dedicated empty cgroup v2 subtree for eBPF |
| `K8S_IR_LABEL_GRANTS` | Exact workload label grants by authenticated user and namespace |
| `K8S_IR_EGRESS` | Optional upstream resolver and TCP destinations for eBPF tests |

See [Cilium policies](policies.html) for the JSON formats.

Choose one image source. Use [token delegation](networking.html#delegate-pod-networking) on a disposable runner. The launcher sets `K8S_IR_CGROUP` and `LIBBPF_BPF_TOKEN_PATH`.

## HTTPS gateway

Set these variables separately from the API credentials. The [gateway](networking.html#local-https-gateway) requires `K8S_IR_NETWORK=ebpf`. Use absolute paths.

| Variable | Meaning |
| --- | --- |
| `K8S_IR_GATEWAY_ROUTES` | Compiled route table. Omit to disable the listener |
| `K8S_IR_GATEWAY_CERT` | PEM certificate chain for the listener |
| `K8S_IR_GATEWAY_KEY` | Matching private key |
| `K8S_IR_GATEWAY_CA` | Trusted CA bundle, required for HTTPS backends |
| `K8S_IR_GATEWAY_PORT` | Loopback port. Omit for automatic allocation |

## Persistent state

```bash
work="$(mktemp -d)"
K8S_IR_DB="$work/cluster.db" bazel-bin/k8s-ir
```

`K8S_IR_DB` selects a SQLite file. Reuse its absolute path on restart to retain stored objects, ownership and resource versions. A second writer fails to start. Interrupted containers are marked failed and old process IDs and watch history are discarded.

> Secrets are stored in plaintext. Keep the database in a private directory and use disposable credentials.

## TLS and access

Set `K8S_IR_CERT` and `K8S_IR_KEY` to absolute paths for a PEM certificate and key. The server publishes the certificate in each namespace.

`K8S_IR_TOKENS` accepts a JSON object mapping nonempty bearer tokens to usernames over TLS. Reserve `system:admin` for bootstrap. Grant other users permissions through User subjects in RoleBindings or ClusterRoleBindings.

The readiness endpoint stays public. The authorization subset omits groups, service account tokens and impersonation. For tests, prefer [temporary identities](testing.html#declare-a-fixture).
