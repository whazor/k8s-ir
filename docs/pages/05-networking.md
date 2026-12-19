Guides | network

# Networking

Choose a network mode at startup. Connected Pods run on a private bridge. The API listens on host loopback. With TLS and bearer authentication, it also serves Pods on the private network.

## Select a mode

| Mode | Pod connectivity | TCP Services |
| --- | --- | --- |
| `isolated` | One private namespace per Pod | Disabled |
| `rootless` | Bridge and veth pairs | Round-robin proxy |
| `ebpf` | Bridge and veth pairs | Kernel connect hook |

The default is `isolated`. For a fresh connected development cluster, stop any previous instance and run the following command.

```bash
K8S_IR_NETWORK=rootless ./dev/start
```

Both connected modes need Linux bridge and veth support. The server creates links and routes inside private namespaces.

## Service discovery

Pods receive addresses in `10.42.0.2–254`. ClusterIPs come from `10.43.0.2–254`. The DNS responder at `10.42.0.1` answers UDP and TCP queries for names such as `web`, `web.default` and `web.default.svc.cluster.local`. Short names use the caller’s namespace.

A Service selects Pods by label in its namespace. It can expose up to eight TCP ports with numeric or named targets. Each port supports 64 backends. Headless Services have DNS records for their ready Pods. The catalog routes to ready backends unless the Service publishes unready addresses.

## Test routing

```bash
bazel test //tests/network:rootless
bazel test //tests/network:ebpf
```

The eBPF test boots a disposable Linux VM under QEMU. Use the VM target for privileged checks. The rootless proxy opens a second connection, so the server sees the bridge address. The eBPF hook rewrites the destination directly.

For the full [Immich test](immich.html), run `bazel test //tests/immich:ebpf_vm` on Linux amd64 with KVM access. The guest attaches the hook to a private cgroup and checks that the Service connects to the replacement Pod after a restart.

## Limits

Connected Pods can communicate directly by default. In eBPF mode, [Cilium policies](policies.html) can restrict traffic and enable selected external TCP destinations. Host ingress, IPv6, UDP Services and the standard Kubernetes NetworkPolicy API are unavailable. Use trusted test workloads only.
