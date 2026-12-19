# Cilium policy compatibility

Run a single case while editing the dataplane, then run the suite. Every VM
target has an independent Bazel result. QEMU uses KVM when available and
falls back to CPU emulation.

```bash
bazel test //tests/cilium:openclaw --test_output=all
bazel test --jobs=2 //tests/cilium:connectivity
bazel test --jobs=2 //tests/cilium:all_policies //tests/cilium:admission
```

[fixtures.bzl](fixtures.bzl) pins the raw YAML by SHA-256. A Bazel action
renders each case with Nix Python and PyYAML. Test credentials are short-lived
and generated outside the build inputs. The guest has no NIC or shared host
directories. Its API creates Pods, Services and policies. The harness opens
sockets inside the running Pods' network namespaces and cgroup. This exercises
the kernel hooks, Service map, policy compiler and proxy together.

## What the tests cover

The [Cilium CLI connectivity builders](https://github.com/cilium/cilium-cli/tree/v0.20.3/vendor/github.com/cilium/cilium/cilium-cli/connectivity/builder)
supply 11 policy fixtures. Five tests also use their Go expectation callbacks
directly. The Bazel target `//tests/cilium:expectations` extracts the pinned
functions, compiles them offline and evaluates 18 actions. The
[adapter](oracle/check.go) supplies the labels, path and port each callback
reads. [check.py](check.py) compares each result with actual traffic to both
the Pod and the Service. A transport drop maps to a socket permission error,
an HTTP rejection to 403 and a successful request to 200 with an echo body.

The five cases are `client_egress_to_echo_deny`, `echo_ingress_from_other_client_deny`,
`echo_ingress_from_other_client`, `client_egress_l7_http_method` and
`echo_ingress_l7_http`. The harness selects single-node actions and companion
policies, including DNS for HTTP egress and an overlapping ingress allow for
the explicit deny test. Other assertions are local. This skips upstream
cluster discovery, agent diagnostics, Hubble events and multi-node scenarios.
The Go toolchain is only used to generate test data.

| Target | Traffic checked |
| --- | --- |
| `client_egress_to_echo`, `client_egress_to_echo_expression` | Allow the labelled backend on 8080, reject 8081 and a changed identity |
| `client_egress_to_echo_deny`, `echo_ingress_from_other_client_deny`, `deny_all_ingress` | Deny new connections and recover after policy deletion |
| `allow_ingress_specific_ns_ccnp`, `echo_ingress_from_other_client` | Separate namespaces and consumer identities |
| `client_egress_l7_http_method`, `echo_ingress_l7_http` | Check method, path and required header |
| `client_egress_only_dns`, `client_egress_to_fqdns` | Check cluster DNS, DNS-derived ports and expiry |

The larger suite also selects complete policy documents from
[Biohazard](https://github.com/JJGadgets/Biohazard/tree/7df4168b31ce641dc36e2b016167b5b595734fb3/kube/deploy).
The template values and selected document names are in [render.py](render.py).

| Target | Traffic checked |
| --- | --- |
| `envoy` | Internal versus external gateway labels |
| `authentik` | OIDC over HTTPS, admin path denial, invalid CA, Secret rotation and revocation |
| `openclaw` | MCP root and descendants, lookalike and ambiguous paths |
| `metrics` | GET-only monitoring alongside unrestricted inference TCP |
| `postgres` | Cluster label and port 5432, including label removal |
| `egress` | GitHub, Discord, R2, DNS inspection and the IoT subnet |
| `additive` | A broad grant overlaps a narrow HTTP rule, then is removed |

The backend is a small HTTP echo server, including on the database port.
The tests exercise network permissions without installing those applications.
The egress fixture answers DNS in the VM's original namespace, changes
the returned IP and uses a four-second TTL. No real third-party service
receives requests.

[admission.py](admission.py) runs separately against the TLS API with two
bearer identities. It tests delegated labels, unauthorized grants, workload
templates, updates to already privileged objects and policy administration.

See the [policy guide](../../docs/pages/05-policies.md) for configuration and limits.
