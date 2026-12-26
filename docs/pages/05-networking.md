Guides | network

# Networking

Pods run on a private bridge. Kernel eBPF hooks route TCP and UDP Services. The API listens on host loopback. With TLS and bearer authentication, it also serves Pods on the private network.

## Delegate Pod networking

A server with an image catalog or Nix bundle requires eBPF. Startup fails if the kernel hooks cannot attach. To work with API objects alone, omit the image source and network settings.

On a trusted disposable systemd runner, use Python 3.12+, passwordless sudo, unprivileged user namespaces, a kernel with BPF tokens and token-aware libbpf. Enable Linux bridge, veth and OverlayFS support. Build the helper once.

```bash
cargo build --locked --jobs 2 --manifest-path dev/bpf-token/Cargo.toml
./dev/start --token
```

The launcher asks systemd for a delegated cgroup and creates a user namespace for the calling user. The Rust helper runs once as root to authorize the BPF filesystem. The unprivileged server uses the token to attach hooks to the empty Pod cgroup. The token limits commands and program types. Use only trusted helpers, images and jobs.

## Service discovery

Pods receive an IPv4 address in `10.42.0.0/24` and an IPv6 address in `fd42::/64`. Services default to IPv4. Set `spec.ipFamilies: [IPv6]` for an IPv6-only Service. With `PreferDualStack` or `RequireDualStack`, the server assigns one ClusterIP from each of `10.43.0.0/24` and `fd43::/64` and publishes separate EndpointSlices. List IPv6 first to make it the primary family.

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

## Local HTTPS gateway

Use [k8s_gateway](bazel-rules.html#k8s_gateway) to compile selected HTTPRoutes for one loopback HTTPS listener. Start the server with the [gateway settings](configuration.html#https-gateway). The second line of stdout gives the listener URL. Use the same hostname for TLS and the HTTP Host header.

The gateway tries exact paths first, then the longest matching prefix at a path boundary. Each request resolves the selected Service’s current IPv4 address, even when IPv6 is primary. The gateway joins the Pod cgroup for upstream connections. When policy enforcement requires a Pod identity, the gateway has none and these connections fail closed. A missing Service returns 503. A failed upstream TLS check returns 502.

Run `bazel test --run_under="$PWD/dev/bpf-token/run" //tests/network:gateway` to try both HTTP and HTTPS backends with temporary certificates. Use trusted routes only. This local HTTP/1.1 proxy buffers up to 1 MiB per request and 16 MiB per response. Streaming, upgrades and gRPC are unsupported.

## Test routing

```bash
bazel test //tests/network:ebpf
bazel test //tests/network:dual_stack
```

The eBPF and dual-stack tests each boot a disposable Linux VM under QEMU. The eBPF hooks rewrite socket destinations directly. The backend sees the source Pod address.

For the full [Immich test](immich.html), run `bazel test //tests/immich:ebpf_vm` on Linux amd64 with KVM access. The guest attaches the hook to a private cgroup and checks that the Service connects to the replacement Pod after a restart.

## Limits

Pods can communicate directly by default. [Kubernetes NetworkPolicy and Cilium policies](policies.html) can restrict traffic. IPv6 covers internal Pod and Service traffic. The API, resolver and configured external TCP destinations use IPv4. External ingress and SCTP are unavailable. Use trusted test workloads only.
