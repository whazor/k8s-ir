"""Exercise the upstream policy documents with socket traffic in a fresh VM."""

import http.client
import json
import os
import sys
import time
from pathlib import Path

from cluster import running_server
from pod import external, inside, query, request, serve

server, busybox, mode = sys.argv[1:]
case, manifests, actions = json.loads(Path("/fixture.json").read_text())
print("Policy case", case, flush=True)
tmp = Path(os.environ["TEST_TMPDIR"])
root = tmp / "rootfs"
for d in ["dev", "proc", "bin", "etc"]:
    (root / d).mkdir(parents=True)
(root / "bin/busybox").touch()
image = "nix:0/cilium-test"
(tmp / "image").write_text(image)
spec = {
    "ociVersion": "1.1.0",
    "root": {"path": "rootfs", "readonly": True},
    "process": {"args": [], "user": {"uid": 0, "gid": 0}, "noNewPrivileges": True, "cwd": "/"},
    "mounts": [
        {"type": "bind", "source": busybox, "destination": "/bin/busybox", "options": ["bind", "ro"]},
        {"type": "proc", "source": "proc", "destination": "/proc"},
    ],
    "linux": {
        "namespaces": [{"type": t} for t in ("user", "pid", "mount", "ipc", "uts")],
        "uidMappings": [{"hostID": 0, "containerID": 0, "size": 1}],
        "gidMappings": [{"hostID": 0, "containerID": 0, "size": 1}],
    },
}


def bundle(seconds):
    spec["process"]["args"] = ["/bin/busybox", "sleep", str(seconds)]
    (tmp / "network.json").write_text(json.dumps(spec))


def api(path, body=None, method=None, expected=(200, 201)):
    client.request(method or ("POST" if body else "GET"), path, json.dumps(body) if body else None)
    res = client.getresponse()
    raw = res.read()
    assert res.status in expected, (path, res.status, raw)
    return json.loads(raw)


def pod(ns, name, labels, seconds):
    bundle(seconds)
    url = f"/api/v1/namespaces/{ns}/pods"
    api(
        url,
        {
            "metadata": {"name": name, "labels": labels},
            "spec": {"containers": [{"name": "test", "image": image}]},
        },
    )
    for _ in range(400):
        for p in Path("/proc").glob("[0-9]*/cmdline"):
            try:
                if p.read_bytes().endswith(f"sleep\0{seconds}\0".encode()):
                    return p.parent.name, api(url + "/" + name)["status"]["podIP"]
            except (FileNotFoundError, ProcessLookupError):
                continue
        time.sleep(0.025)
    raise AssertionError(api(url + "/" + name))


def apply(m, expected=(201,)):
    path = "/apis/cilium.io/v2/"
    if m["kind"] == "CiliumNetworkPolicy":
        path += "namespaces/" + m["metadata"].get("namespace", "cilium-test") + "/ciliumnetworkpolicies"
    else:
        path += "ciliumclusterwidenetworkpolicies"
    api(path, m, expected=expected)
    return path + "/" + m["metadata"]["name"]


def run():
    ns = "cilium-test"
    client_ns, backend_ns = {
        "envoy": ("ingress", "budget"),
        "allow_ingress_specific_ns_ccnp": ("cilium-test-ccnp2", "cilium-test-ccnp1"),
        "openclaw": ("openclaw", "trilium"),
        "authentik": ("consumer", "authentik"),
        "metrics": ("monitoring", "llmkube"),
        "postgres": ("consumer", "db"),
    }.get(case, (ns, ns))
    for name in {client_ns, backend_ns}:
        api("/api/v1/namespaces", {"metadata": {"name": name}})
    kind = "ccnp" if "ccnp" in case else "echo"
    labels = {
        "kind": kind,
        "app.kubernetes.io/name": backend_ns,
        "app.kubernetes.io/controller": "app",
        "cnpg.io/cluster": "pg-example",
        "inference.llmkube.dev/runtime": "vllm",
    }
    if case == "envoy":
        labels["ingress.home.arpa/envoy-internal"] = "allow"
    backend, ip = pod(backend_ns, "echo", labels, 8701)
    port = {"postgres": 5432, "authentik": 9443}.get(case, 8080)
    tls = case == "authentik"
    with inside(backend):
        serve(ip, port, tls)
        serve(ip, 8081)
    svc = api(
        f"/api/v1/namespaces/{backend_ns}/services",
        {
            "metadata": {"name": "echo"},
            "spec": {"selector": {"kind": kind}, "ports": [{"port": 80, "targetPort": port}]},
        },
    )
    vip = svc["spec"]["clusterIP"]
    who = {
        "kind": "client",
        "other": "client",
        "prometheus": "kps",
        "db.home.arpa/pg": "pg-example",
        "authentik.home.arpa/oidc": "allow",
        "egress.home.arpa/github": "allow",
    }
    if case == "envoy":
        who["app.kubernetes.io/managed-by"] = "envoy-gateway"
        who["gateway.networking.k8s.io/gateway-name"] = "envoy-internal"
    src, _ = pod(client_ns, "client", who, 8702)
    src_url = f"/api/v1/namespaces/{client_ns}/pods/client"

    def relabel(**labels):
        api(src_url, {"metadata": {"labels": labels}}, "PATCH")

    def check(expected, path="/", **kw):
        for addr, dst in [(ip, port), (vip, 80)]:
            actual = request(src, addr, dst, path, tls=tls, **kw)
            print(addr, dst, path, actual, flush=True)
            assert actual == expected, (expected, actual)

    check(200)
    if tls:
        for name, keys in [
            ("authentik-tls", {"tls.crt": "crt", "tls.key": "key"}),
            ("public-ca", {"ca.crt": "crt"}),
        ]:
            api(
                "/api/v1/namespaces/authentik/secrets",
                {
                    "metadata": {"name": name},
                    "stringData": {k: Path("/" + f + ".pem").read_text() for k, f in keys.items()},
                },
            )
    invalid = {
        "metadata": {"name": "typo", "namespace": backend_ns},
        "kind": "CiliumNetworkPolicy",
        "spec": {"endpointSelector": {}, "ingress": [{"fromEndpoint": []}]},
    }
    apply(invalid, expected=(422,))
    urls = [apply(m) for m in manifests]
    if actions:
        for action in actions:
            relabel(**{"other": None, **action["Src"]})
            dst = {"other": None, "first": None, **action["Dst"]}
            api(
                f"/api/v1/namespaces/{backend_ns}/pods/echo",
                {"metadata": {"labels": dst}},
                "PATCH",
            )
            check(action["Expected"], action["Path"], method=action["Method"], headers=action["Headers"])
        if case.endswith("_deny"):
            api(urls[0], method="DELETE")
            check(200)
        if case == "client_egress_l7_http_method":
            check(403, "/elsewhere", method="POST")
    elif case in ("client_egress_to_echo", "client_egress_to_echo_expression"):
        check(200)
        assert request(src, ip, 8081) == "denied"
        api(
            f"/api/v1/namespaces/{backend_ns}/pods/echo",
            {"metadata": {"labels": {"kind": "different"}}},
            "PATCH",
        )
        assert request(src, ip, port) == "denied"
    elif case == "deny_all_ingress":
        check("denied")
        api(urls[0], method="DELETE")
        check(200)
    elif case == "allow_ingress_specific_ns_ccnp":
        check(200)
        stranger, _ = pod(backend_ns, "other", who, 8703)
        assert request(stranger, ip, port) == "denied"
    elif case == "additive":
        check(200, "/private")
        api(urls[1], method="DELETE")
        check(403, "/private")
    elif case == "envoy":
        check(200)
        relabel(**{"gateway.networking.k8s.io/gateway-name": "envoy-external"})
        check("denied")
    elif case == "openclaw":
        check(200, "/mcp")
        check(200, "/mcp/run", method="POST")
        for path in ["/admin", "/mcp-admin", "/mcp/../admin", "/mcp/%2e%2e/admin"]:
            check(403, path)
    elif case == "metrics":
        check(200, "/metrics")
        check(403, "/metrics", method="POST")
        check(403, "/v1/completions")
        relabel(**{"ai.internal/llmkube": "allow"})
        check(200, "/v1/completions")
    elif case == "postgres":
        check(200)
        assert request(src, ip, 8081) == "denied"
        relabel(**{"db.home.arpa/pg": "pg-other"})
        check("denied")
    elif tls:
        check(200, "/application/o/token/", method="POST")
        check(403, "/api/v3/admin/")
        api("/api/v1/namespaces/authentik/secrets/public-ca", {"stringData": {"ca.crt": "bad"}}, "PATCH")
        check("denied", "/application/o/token/")
        api(
            "/api/v1/namespaces/authentik/secrets/public-ca",
            {"stringData": {"ca.crt": Path("/crt.pem").read_text()}},
            "PATCH",
        )
        check(200, "/application/o/token/")
        relabel(**{"authentik.home.arpa/oidc": None})
        check("denied")
    elif case == "client_egress_only_dns":
        assert query(src, "echo.cilium-test.svc.cluster.local") == (0, vip)
        check("denied")
    elif case in ("client_egress_to_fqdns", "egress"):
        if case == "client_egress_to_fqdns":
            dns = {
                "metadata": {"name": "allow-dns"},
                "kind": "CiliumNetworkPolicy",
                "spec": {
                    "endpointSelector": {"matchLabels": {"kind": "client"}},
                    "egress": [
                        {
                            "toPorts": [
                                {
                                    "ports": [{"port": "53", "protocol": "UDP"}],
                                    "rules": {"dns": [{"matchPattern": "*"}]},
                                }
                            ]
                        }
                    ],
                },
            }
            apply(dns)
        else:
            assert query(src, "evilgithub.com")[0] == 5
        target = "192.0.2.10"
        dst = 443 if case == "egress" else 80
        assert request(src, target, dst) == "denied"
        assert query(src, "github.com") == (0, target)
        assert request(src, target, dst) == 200
        assert request(src, target, 80 if dst == 443 else 443) == "denied"
        time.sleep(5)
        assert request(src, target, dst) == "denied"
        if case == "egress":
            relabel(**{"dns.home.arpa/l7": "true"})
            assert query(src, "echo.cilium-test.svc.cluster.local") == (0, vip)
            relabel(**{"dns.home.arpa/l7": None})
            for label, domain in [
                ("github", "api.github.com"),
                ("discord", "gateway.discord.gg"),
                ("r2", "bucket.r2.cloudflarestorage.com"),
            ]:
                key = "egress.home.arpa/" + label
                relabel(**{key: "allow"})
                assert query(src, domain) == (0, "192.0.2.11")
                assert request(src, "192.0.2.11", 443) == 200
                relabel(**{key: None})
                assert request(src, "192.0.2.11", 443) == "denied"
            relabel(**{"egress.home.arpa/iot": "allow"})
            assert request(src, target, 80) == 200
    else:
        raise AssertionError(case)


env = dict(os.environ, K8S_IR_NETWORK=mode, K8S_IR_BUNDLE=str(tmp))
if case in ("egress", "client_egress_to_fqdns"):
    external()
    env["K8S_IR_EGRESS"] = json.dumps(
        {
            "targets": [{"ip": "192.0.2.10", "ports": [80]}, {"cidr": "192.0.2.0/24", "ports": [443]}],
            "resolver": "192.0.2.10",
        }
    )
bundle(1)
with running_server(server, env) as (_, url):
    client = http.client.HTTPConnection(url.split("//")[1], timeout=10)
    run()
