Guides | network

# Networking

Choose a network mode at startup. Connected Pods run on a private bridge. The API listens on host loopback. With TLS and bearer authentication, it also serves Pods on the private network.

## Select a mode

| Mode | Pod connectivity | TCP and UDP Services |
| --- | --- | --- |
| `isolated` | One private namespace per Pod | Disabled |
| `rootless` | Bridge and veth pairs | Round-robin proxy |
| `ebpf` | Bridge and veth pairs | Kernel socket hooks |

The default is `isolated`. For a fresh connected development cluster, stop any previous instance and run the following command.

```bash
K8S_IR_NETWORK=rootless ./dev/start
```

Both connected modes need Linux bridge and veth support. The server creates links and routes inside private namespaces.

## Service discovery

Connected Pods receive an IPv4 address in `10.42.0.0/24` and an IPv6 address in `fd42::/64`. Services default to IPv4. Set `spec.ipFamilies: [IPv6]` for an IPv6-only Service. With `PreferDualStack` or `RequireDualStack`, the server assigns one ClusterIP from each of `10.43.0.0/24` and `fd43::/64` and publishes separate EndpointSlices. List IPv6 first to make it the primary family.

```yaml
apiVersion: v1
kind: Service
metadata:
  name: echo
spec:
  ipFamilyPolicy: RequireDualStack
  ipFamilies: [IPv4, IPv6]
  selector:
    app: echo
  ports:
    - {name: stream, protocol: TCP, port: 80, targetPort: 8080}
    - {name: datagram, protocol: UDP, port: 80, targetPort: 8080}
```

Look up `echo` with A or AAAA, or query `_datagram._udp.echo` for its SRV record. The DNS responder at `10.42.0.1` answers UDP and TCP queries for names such as `web`, `web.default` and `web.default.svc.cluster.local`. Short names use the caller’s namespace.

A Service selects Pods by label in its namespace. It can expose up to eight TCP or UDP ports with numeric or named targets. Each port supports 64 backends. Headless Services have DNS records for their ready Pods. The catalog routes to ready backends unless the Service publishes unready addresses.

## Test routing

```bash
bazel test //tests/network:rootless
bazel test //tests/network:ebpf
bazel test //tests/network:dual_stack
```

The eBPF and dual-stack tests each boot a disposable Linux VM under QEMU. Use the VM target for privileged checks. The rootless proxy opens a backend socket, so the server sees the bridge address. UDP clients keep the same backend until it disappears or the session is idle for 30 seconds. The eBPF hook rewrites the destination directly.

For the full [Immich test](immich.html), run `bazel test //tests/immich:ebpf_vm` on Linux amd64 with KVM access. The guest attaches the hook to a private cgroup and checks that the Service connects to the replacement Pod after a restart.

## Limits

Connected Pods can communicate directly by default. In eBPF mode, [Kubernetes NetworkPolicy and Cilium policies](policies.html) can restrict traffic. IPv6 covers internal Pod and Service traffic. The API, resolver and configured external TCP destinations use IPv4. Host ingress and SCTP are unavailable. Use trusted test workloads only.
