"""Probe both dataplanes from real Pod namespaces in the network test VM."""
import contextlib
import http.client
import json
import os
from pathlib import Path
import socket
import struct
import sys
import time

from cluster import running_server

server, busybox, _ = sys.argv[1:]
tmp = Path(os.environ["TEST_TMPDIR"])
root = tmp / "rootfs"
for d in ("dev", "proc", "bin", "etc"):
    (root / d).mkdir(parents=True)
(root / "bin/busybox").touch()
image = "nix:0/dual"
(tmp / "image").write_text(image)
spec = {
    "ociVersion": "1.1.0", "root": {"path": "rootfs", "readonly": True},
    "process": {"user": {"uid": 0, "gid": 0}, "noNewPrivileges": True, "cwd": "/"},
    "mounts": [{"type": "bind", "source": busybox, "destination": "/bin/busybox", "options": ["bind", "ro"]},
               {"type": "proc", "source": "proc", "destination": "/proc"}],
    "linux": {"namespaces": [{"type": t} for t in ("user", "pid", "mount", "ipc", "uts")],
              "uidMappings": [{"hostID": 0, "containerID": 0, "size": 1}],
              "gidMappings": [{"hostID": 0, "containerID": 0, "size": 1}]},
}


def bundle(seconds):
    spec["process"]["args"] = ["/bin/busybox", "sleep", str(seconds)]
    (tmp / "network.json").write_text(json.dumps(spec))


def api(path, body=None, method=None, status=(200, 201)):
    client.request(method or ("POST" if body else "GET"), path, json.dumps(body) if body else None)
    response = client.getresponse()
    data = response.read()
    assert response.status in status, (path, response.status, data)
    return json.loads(data)


def pod(ns, name, seconds):
    if mode == "ebpf":
        seconds += 100
    bundle(seconds)
    url = f"/api/v1/namespaces/{ns}/pods"
    ports = [{"name": "echo", "containerPort": 8080, "protocol": "UDP"}]
    api(url, {"metadata": {"name": name, "labels": {"app": name}},
              "spec": {"containers": [{"name": "test", "image": image, "ports": ports}]}})
    for _ in range(300):
        for path in Path("/proc").glob("[0-9]*/cmdline"):
            try:
                if path.read_bytes().endswith(f"sleep\0{seconds}\0".encode()):
                    status = api(url + "/" + name)["status"]
                    return path.parent.name, [p["ip"] for p in status["podIPs"]]
            except (FileNotFoundError, ProcessLookupError):
                continue
        time.sleep(.025)
    raise AssertionError(api(url + "/" + name))


@contextlib.contextmanager
def inside(pid):
    with open("/proc/self/ns/net", "rb", buffering=0) as orig:
        try:
            if mode == "ebpf":
                Path(os.environ["K8S_IR_CGROUP"], "cgroup.procs").write_text("0")
            with open(f"/proc/{pid}/ns/net", "rb", buffering=0) as ns:
                os.setns(ns.fileno())
            yield
        finally:
            os.setns(orig.fileno())
            if mode == "ebpf":
                Path("/sys/fs/cgroup/cgroup.procs").write_text("0")


def sock(ip, kind):
    s = socket.socket(socket.AF_INET6 if ":" in ip else socket.AF_INET, kind)
    s.settimeout(3)
    return s


def check():
    api("/api/v1/namespaces", {"metadata": {"name": "clients", "labels": {"group": "test"}}})
    dst, ips = pod("default", "echo", 8501)
    src, clients = pod("clients", "client", 8502)
    assert ips == ["10.42.0.2", "fd42::2"], ips
    services = "/api/v1/namespaces/default/services"
    ports = [{"name": "web", "port": 80, "targetPort": 8080},
             {"name": "dns", "port": 80, "targetPort": "echo", "protocol": "UDP"}]
    service = {"selector": {"app": "echo"}, "ports": ports, "ipFamilyPolicy": "RequireDualStack"}
    vip = api(services, {"metadata": {"name": "dual"}, "spec": service})["spec"]
    assert vip["clusterIPs"] == ["10.43.0.2", "fd43::2"], vip
    slices = api("/apis/discovery.k8s.io/v1/namespaces/default/endpointslices")["items"]
    assert {s["endpoints"][0]["addresses"][0] for s in slices} == set(ips), slices
    for s in slices:
        assert {p["protocol"] for p in s["ports"]} == {"TCP", "UDP"}, s
    v6 = api(services, {"metadata": {"name": "only"}, "spec": {
        "selector": {"app": "echo"}, "ports": ports, "ipFamilies": ["IPv6"]}})["spec"]
    assert v6["clusterIPs"] == ["fd43::3"], v6
    for families in (["IPv4", "IPv4"], ["IPv5"]):
        api(services, {"metadata": {"name": "invalid"}, "spec": dict(service, ipFamilies=families)}, status=(422,))
    for policy, addresses in [("PreferDualStack", ["fd43::3", "10.43.0.3"]), ("SingleStack", ["fd43::3"])]:
        updated = api(services + "/only", {"spec": {"ipFamilyPolicy": policy}}, "PATCH")["spec"]
        assert updated["clusterIPs"] == addresses, updated
    with inside(src), sock("10.42.0.1", socket.SOCK_DGRAM) as dns:
        for name, kind, expected in [(b"\x04dual", 28, socket.inet_pton(socket.AF_INET6, "fd43::2")),
                                     (b"\x04_dns\x04_udp\x04dual", 33, b"\x04dual\x07default\x03svc\x07cluster\x05local\0")]:
            q = struct.pack("!6H", 12, 256, 1, 0, 0, 0) + name + b"\x07default\0" + struct.pack("!HH", kind, 1)
            dns.sendto(q, ("10.42.0.1", 53))
            result = dns.recv(2048)
            assert result.endswith(expected), result

    def probe(ip, port, udp, allowed=True, connected=False):
        print(mode, ip, port, "UDP" if udp else "TCP", "allow" if allowed else "deny", flush=True)
        index = int(":" in ip and not ip.startswith("::ffff:"))
        kind = socket.SOCK_DGRAM if udp else socket.SOCK_STREAM
        with inside(dst), sock(ips[index], kind) as listener:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind((ips[index], 8080))
            if not udp:
                listener.listen()
            with inside(src), sock(ip, kind) as caller:
                try:
                    if not udp or connected:
                        caller.connect((ip, port))
                        caller.send(b"hello")
                    else:
                        caller.sendto(b"hello", (ip, port))
                except PermissionError:
                    assert not allowed
                    return
                assert allowed
                if udp:
                    data, peer = listener.recvfrom(1024)
                    assert data == b"hello"
                    listener.sendto(b"ok", peer)
                    data, peer = caller.recvfrom(1024)
                    assert data == b"ok" and peer[:2] == (ip, port), (data, peer)
                else:
                    with listener.accept()[0] as stream:
                        assert stream.recv(5) == b"hello"

    for ip in vip["clusterIPs"] + v6["clusterIPs"]:
        probe(ip, 80, False)
        probe(ip, 80, True)
        probe(ip, 80, True, connected=True)
    v4 = api(services, {"metadata": {"name": "ipv4"}, "spec": {
        "selector": {"app": "echo"}, "ports": ports}})["spec"]
    # A dual-stack Service also has an IPv6 map entry at the same slot.
    # An IPv4-only Service catches use of the wrong address family during lookup.
    mapped = "::ffff:" + v4["clusterIP"]
    probe(mapped, 80, False)
    probe("::ffff:" + vip["clusterIPs"][0], 80, False)
    rules = "/apis/networking.k8s.io/v1/namespaces/default/networkpolicies"
    deny = {"metadata": {"name": "isolate"}, "spec": {"podSelector": {}}}
    if mode == "rootless":
        api(rules, deny, status=(403,))
        return
    for rule in [{"from": [{}]}, {"ports": [{"port": 80, "protocol": "SCTP"}]},
                 {"from": [{"ipBlock": {"cidr": "fd42::/64", "except": ["10.0.0.0/8"]}}]}]:
        api(rules, {"metadata": {"name": "invalid"}, "spec": {"podSelector": {}, "ingress": [rule]}},
            status=(422,))
    assert api(rules, deny)["spec"]["policyTypes"] == ["Ingress"]
    probe(mapped, 80, False, False)
    for ip in vip["clusterIPs"]:
        probe(ip, 80, False, False)
        probe(ip, 80, True, False)
    peer = {"namespaceSelector": {"matchLabels": {"group": "test"}},
            "podSelector": {"matchExpressions": [{"key": "app", "operator": "In", "values": ["client"]}]}}
    allow = {"podSelector": {"matchLabels": {"app": "echo"}},
             "ingress": [{"from": [peer], "ports": [{"port": "echo", "protocol": "UDP"}]}]}
    api(rules, {"metadata": {"name": "allow"}, "spec": allow})
    # Reply datagrams remain permitted under a separate egress isolation policy.
    api(rules, {"metadata": {"name": "no-egress"}, "spec": {"podSelector": {}, "policyTypes": ["Egress"]}})
    for ip in vip["clusterIPs"]:
        probe(ip, 80, True)
        probe(ip, 80, False, False)
    cilium = "/apis/cilium.io/v2/namespaces/default/ciliumnetworkpolicies"
    api(cilium, {"metadata": {"name": "block"}, "spec": {
        "endpointSelector": {}, "ingressDeny": [{"fromEntities": ["all"]}]}})
    probe(vip["clusterIPs"][1], 80, True, False)
    api(cilium + "/block", method="DELETE")
    probe(vip["clusterIPs"][1], 80, True)
    api("/api/v1/namespaces/clients", {"metadata": {"labels": {"group": "other"}}}, "PATCH")
    probe(ips[1], 8080, True, False)
    api(rules + "/allow", {"spec": {"ingress": [{}]}}, "PATCH")
    out = rules.replace("default", "clients")
    api(out, {"metadata": {"name": "egress"}, "spec": {
        "podSelector": {}, "policyTypes": ["Egress"], "egress": [{
            "to": [{"ipBlock": {"cidr": "fd42::/64", "except": ["fd42::4/126"]}}],
            "ports": [{"port": 8079, "endPort": 8081}]}]}})
    probe(vip["clusterIPs"][1], 80, False)
    probe(vip["clusterIPs"][0], 80, False, False)
    probe(ips[1], 8080, True, False)
    api(out + "/egress", {"spec": {"egress": [{"to": [
        {"ipBlock": {"cidr": "fd42::/64", "except": ["fd42::2/128"]}}]}]}}, "PATCH")
    probe(ips[1], 8080, False, False)
    api(out + "/egress", method="DELETE")
    probe(ips[0], 8080, False)


for mode in ("rootless", "ebpf"):
    bundle(1)
    with running_server(server, dict(os.environ, K8S_IR_NETWORK=mode, K8S_IR_BUNDLE=str(tmp))) as (_, url):
        client = http.client.HTTPConnection(url.split("//")[1], timeout=10)
        check()
        client.close()
