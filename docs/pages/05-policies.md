Guides | network

# Network policies

Use [eBPF mode](networking.html) for Kubernetes NetworkPolicy and Cilium policies. The other modes reject policy writes. Keep the guest disposable and use test credentials.

## Restrict incoming traffic with NetworkPolicy

This example isolates Pods labelled `app: echo` in the policy namespace. It allows UDP traffic to port 8080 from Pods labelled `app: client` in the `clients` namespace. Both selectors must match because they belong to the same peer.

```yaml
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: echo
spec:
  podSelector:
    matchLabels: {app: echo}
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels: {kubernetes.io/metadata.name: clients}
          podSelector:
            matchLabels: {app: client}
      ports:
        - {protocol: UDP, port: 8080}
```

Ingress and egress rules support label expressions, IPv4 and IPv6 `ipBlock` with `except`, named destination ports and numeric TCP or UDP ports. A range from `port` through `endPort` can span up to 256 ports. Service traffic is evaluated against the selected backend IP and target port. For the [dual-stack Service example](networking.html#service-discovery), that means port 8080.

An empty rule list isolates the direction selected by `policyTypes`. A rule of `{}` allows every peer and port in that direction. Grants from matching policies combine, and explicit Cilium denies take priority.

## Cilium policies

The server implements a subset of `cilium.io/v2` for single-node tests.

### Let the provider define access

This policy in the provider's namespace allows Pods with `tools.home.arpa/mcp: allow` to call two HTTP paths. The namespace expression permits consumers across namespaces. Without it, a namespaced policy limits endpoint peers to its own namespace by default.

```yaml
apiVersion: cilium.io/v2
kind: CiliumNetworkPolicy
metadata:
  name: notes-mcp
  namespace: notes
spec:
  endpointSelector:
    matchLabels:
      app: notes
  ingress:
    - fromEndpoints:
        - matchLabels:
            tools.home.arpa/mcp: allow
          matchExpressions:
            - key: io.kubernetes.pod.namespace
              operator: Exists
      toPorts:
        - ports:
            - port: "8080"
              protocol: TCP
          rules:
            http:
              - path: "/mcp"
              - path: "/mcp/.*"
```

Set the consumer label on the Pod or its workload template. A `CiliumClusterwideNetworkPolicy` can grant the corresponding egress permission across namespaces. If both directions are restricted, both must allow the connection.

Policies in the same direction add permissions. A broader TCP grant can override an HTTP restriction. Explicit matching deny rules take priority. Grant uninspected TCP to streaming clients only when they should have access to the whole port.

## Control who can claim labels

Enable [TLS and bearer authentication](configuration.html#tls-and-access). Only `system:admin` can write policies in authenticated mode. Without authentication the local caller is trusted.

The default authenticated checks protect permission labels under `*.home.arpa` and reserved identity labels. Set `K8S_IR_LABEL_GRANTS` to require exact approval of every label on a submitted workload or template for non-admin callers. Include ordinary application labels in the grant.

```bash
export K8S_IR_LABEL_GRANTS='{"agent":{"assistant":{"app":"agent","tools.home.arpa/mcp":"allow"}}}'
```

The check covers new objects and edits, including existing labels on the object being changed. A label grant does not confer API write permission. Keep RBAC privileges narrow, especially for Secrets, workload creation and execution inside other Pods.

## Inspect HTTPS selectively

Add these fields to the same `toPorts` entry as the TCP port and HTTP rules. The first Secret supplies `tls.crt` and `tls.key`. The second supplies `ca.crt`. Both belong to the policy namespace in this example.

```yaml
terminatingTLS:
  secret:
    name: authentik-tls
originatingTLS:
  secret:
    name: public-ca
rules:
  http:
    - path: "/application/o/.*"
```

The built-in HTTP/1 proxy terminates TLS and checks the method and path. It requires SNI matching the Host name, verifies the upstream certificate and opens a separate TLS connection. Invalid credentials block the route. HTTP matching uses full POSIX extended expressions on the path without its query. Ambiguous escaped and dot paths are rejected. The proxy buffers requests and responses, forwards a limited header set and has a 30-second timeout. Keep streaming inference on a separate L4 rule.

## Restrict external TCP

The guest has no external route by default. To test external traffic in a connected VM, set an operator-controlled resolver and destination limit before starting the server. These documentation addresses stand in for a test DNS server and a test network.

```bash
export K8S_IR_EGRESS='{"resolver":"192.0.2.10","targets":[{"cidr":"192.0.2.0/24","ports":[443]}]}'
```

Use `ip` instead of `cidr` for a fixed destination. A prefix admits only addresses learned from DNS. The Pod also needs an egress rule for the target. For domain-based access, allow queries to the built-in resolver and pair `rules.dns` with `toFQDNs`. The resolver learns IPv4 addresses from allowed UDP queries per Pod UID, for up to 300 seconds. A shared IP can serve multiple hostnames. An IP grant cannot distinguish their HTTPS requests.

## Verify the behavior

```bash
bazel test //tests/cilium:admission
bazel test --jobs=2 //tests/cilium:connectivity
bazel test --jobs=2 //tests/cilium:all_policies
```

The connectivity suite renders 11 policy inputs from Cilium CLI v0.20.3. Five cases compile Cilium's own Go callbacks to predict which probes should succeed. The other cases use local assertions. The larger suite also exercises provider policies from Biohazard and overlapping grants. Each connectivity target boots a private Linux VM, places probes in actual Pod network namespaces and checks traffic. The external test uses a local DNS fixture with changing answers and no Internet access.

The tests cover selected policy semantics. They do not run the full Cilium CLI, Envoy, Hubble, multi-node routing or the Cilium agent. The controller derives identities from Pod metadata and the kernel network namespace. It does not expose CiliumIdentity resources.

## Limits

Policy changes apply to new connections and unconnected UDP sends. Established sockets can continue. Enforcement covers managed Pod sockets in the dedicated cgroup. Host processes, privileged workloads and raw packet injection are outside this model. Only eBPF mode accepts these policy objects. IPv6 supports TCP and UDP policy checks. Traffic requiring HTTP or TLS inspection is blocked on IPv6. Unsupported rule shapes are rejected.

The HTTP proxy buffers up to 8 MiB per request and 16 MiB per response. The server tracks up to 1,024 DNS leases and allocates up to 256 distinct proxy listeners over its lifetime. Each new destination, port or TLS credential version can require a new listener. Once the limit is reached, new routes that need another listener are denied. Use fresh clusters for independent test runs.
