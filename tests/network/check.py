import http.client
import json
import os
from pathlib import Path
import subprocess
import sys
import time

from cluster import running_server

server, busybox, mode = sys.argv[1:]
tmp = Path(os.environ["TEST_TMPDIR"])
image = "nix:0/network-test"
pods = "/api/v1/namespaces/default/pods"
services = "/api/v1/namespaces/default/services"
root = tmp / "rootfs"
root.mkdir()
for name in ["dev", "proc", "bin", "etc"]:
    (root / name).mkdir()
(root / "bin/busybox").touch()
(root / "etc/resolv.conf").write_text("nameserver 10.42.0.1\noptions attempts:1 timeout:2\n")
(tmp / "image").write_text(image)

def bundle(script):
    spec = {"ociVersion": "1.1.0", "root": {"path": "rootfs", "readonly": True},
            "process": {"args": ["/bin/busybox","sh","-ec",script], "env": ["PATH=/bin"],
                        "user": {"uid": 0, "gid": 0}, "noNewPrivileges": True, "cwd": "/"},
            "mounts": [{"type":"bind","source":busybox,"destination":"/bin/busybox","options":["bind","ro"]},
                       {"type":"tmpfs","source":"tmpfs","destination":"/dev","options":["nosuid","mode=0755","size=1m"]},
                       {"type":"proc","source":"proc","destination":"/proc"}],
            "linux":{"namespaces":[{"type":t} for t in ("user","pid","mount","ipc","uts")],
                     "uidMappings":[{"hostID":0,"containerID":0,"size":1}],
                     "gidMappings":[{"hostID":0,"containerID":0,"size":1}]}}
    (tmp / "network.json").write_text(json.dumps(spec))

env = dict(os.environ, K8S_IR_NETWORK=mode, K8S_IR_BUNDLE=str(tmp))
bundle("exit 1")
if mode == "rootless":
    def rejected(message, **options):
        result = subprocess.run([server], env=dict(os.environ, **options), capture_output=True, timeout=4)
        assert result.returncode == 1 and not result.stdout and message in result.stderr, result

    catalog = tmp / "catalog.json"
    images = dict(K8S_IR_IMAGES=str(tmp))
    rejected(b"mutually exclusive", **images, K8S_IR_BUNDLE=str(tmp))
    rejected(b"Cannot enter", K8S_IR_IMAGES=str(tmp / "missing"))
    rejected(b"Cannot read", **images)
    catalog.write_bytes(b" " * 65536)
    rejected(b"65535", **images)
    catalog.write_text("{")
    rejected(b"malformed JSON", **images)
    catalog.write_text("{}")
    rejected(b"rootless or ebpf", **images)
    rejected(b"rootless or ebpf", **images, K8S_IR_NETWORK="isolated")
    for invalid in ("invalid", "ebpf"):
        result = subprocess.run([server], env=dict(env, K8S_IR_NETWORK=invalid, K8S_IR_CGROUP=""),
                                capture_output=True, timeout=4)
        assert result.returncode == 1 and not result.stdout and b"network setup failed" in result.stderr
with running_server(server, env) as (_, url):
    client = http.client.HTTPConnection(url.split("//")[1], timeout=5)
    def api(path, body=None, method=None, expected=(200, 201)):
        client.request(method or ("POST" if body else "GET"), path, json.dumps(body) if body else None)
        res = client.getresponse()
        raw = res.read()
        assert res.status in expected, (res.status, raw)
        return json.loads(raw)

    def pod(name):
        ports = [{"name": "http", "containerPort": 8081 if name == "green" else 8080}]
        return api(pods, {"metadata":{"name":name,"labels":{"app":name,"tier":"test" if name in ("blue", "green") else "client"}},
                   "spec":{"containers":[{"name":"test","image":image,"ports":ports}]}})

    def completed(name):
        for _ in range(300):
            status = api(pods + "/" + name)["status"]
            if status["phase"] != "Pending":
                assert status["phase"] == "Succeeded", status
                return
            time.sleep(.02)
        raise AssertionError(status)

    for name in ("blue", "green"):
        (root / name).mkdir()
        (root / name / "index.html").write_text(name)
    bundle("""
        if busybox ip address | busybox grep -q '10.42.0.2/'; then
            exec busybox httpd -f -p 8080 -h /blue
        fi
        if busybox ip address | busybox grep -q '10.42.0.3/'; then
            exec busybox httpd -f -p 8081 -h /green
        fi
        for i in 1 2 3 4 5 6 7 8 9 10; do
            if [ "$(busybox wget -T 2 -qO- http://10.42.0.2:8080/)" = blue ] &&
               [ "$(busybox wget -T 2 -qO- http://10.42.0.3:8081/)" = green ] &&
               [ "$(busybox wget -T 2 -qO- http://10.43.0.2:8000/)" = blue ] &&
               [ "$(busybox wget -T 2 -qO- http://web:8000/)" = blue ]; then
                exit 0
            fi
            busybox sleep 0.1
        done
        exit 1
    """)
    spec = {"selector": {"app": "blue"}, "ports": [{"port": 8000, "targetPort": "http"}]}
    svc = api(services, {"metadata":{"name":"web"}, "spec":spec})
    assert svc["spec"]["clusterIP"] == "10.43.0.2", svc
    # A slot cannot be reused in either family until its Service disappears.
    other = {"ports": [{"port": 8000}], "ipFamilies": ["IPv6"]}
    v6 = api(services, {"metadata": {"name": "other"}, "spec": other})
    assert v6["spec"]["clusterIP"] == "fd43::3", v6
    v4 = {"ports": [{"port": 8000}], "clusterIP": "10.43.0.3"}
    api(services, {"metadata": {"name": "duplicate"}, "spec": v4}, expected=(422,))
    api(services + "/other", method="DELETE")
    reused = api(services, {"metadata": {"name": "reused"}, "spec": {"ports": v4["ports"]}})
    assert reused["spec"]["clusterIP"] == "10.43.0.3", reused
    api(services + "/reused", method="DELETE")
    for invalid in [{"clusterIP":"10.43.0.2"}, {"clusterIP":"127.0.0.1"},
                    {"type": "ExternalName", "externalName": "-invalid.example"},
                    {"ports": ["invalid"]}, {"ports": [{"port": 80}, {"port": 81}]},
                    {"ports": [{"port": 80, "name": "a"}, {"port": 80, "name": "b"}]},
                    {"ports": [{"port": 80, "name": "a"}, {"port": 81, "name": "a"}]},
                    {"ports":[{"port":8000, "protocol":"SCTP"}]}, {"ports":[{"port":65536}]}]:
        api(services, {"metadata":{"name":"bad"}, "spec":{**spec, **invalid}}, expected=(422,))
    api(services + "/web", {"spec":{"clusterIP":"10.43.0.4"}}, "PATCH", (422,))
    assert pod("blue")["status"]["podIP"] == "10.42.0.2"
    assert pod("green")["status"]["podIP"] == "10.42.0.3"
    pod("first")
    completed("first")
    api(services + "/web", {"spec":{"selector":{"app":"green"}}}, "PATCH")
    bundle('test "$(busybox wget -T 2 -qO- http://web.default.svc.cluster.local:8000/)" = green')
    pod("second")
    completed("second")
    api(services + "/web", {"spec":{"selector":{"app":None, "tier":"test"}}}, "PATCH")
    slices = api("/apis/discovery.k8s.io/v1/namespaces/default/endpointslices?labelSelector=kubernetes.io%2Fservice-name%3Dweb")
    assert {(s["endpoints"][0]["addresses"][0], s["ports"][0]["port"]) for s in slices["items"]} == {
        ("10.42.0.2", 8080), ("10.42.0.3", 8081)}, slices
    # Both servers are selected. Random selection is allowed to choose
    # the same backend twice, so avoid a probabilistic assertion.
    bundle('for i in 1 2 3 4; do case "$(busybox wget -T 2 -qO- http://web:8000/)" in blue|green) :;; *) exit 1;; esac; done')
    pod("both")
    completed("both")
    api(pods + "/blue", method="DELETE")
    bundle('test "$(busybox wget -T 2 -qO- http://web:8000/)" = green')
    pod("remaining")
    completed("remaining")
    # Reordering ports must remove old listeners/map keys before rebinding.
    ports = [{"name": "one", "port": 8000, "targetPort": "http"},
             {"name": "two", "port": 8001, "targetPort": "http"}]
    for index, order in enumerate((ports, ports[::-1])):
        api(services + "/web", {"spec": {"ports": order}}, "PATCH")
        bundle('test "$(busybox wget -T 2 -qO- http://web:8000/)" = green && test "$(busybox wget -T 2 -qO- http://web:8001/)" = green')
        pod("multi-" + str(index))
        completed("multi-" + str(index))
    bundle("""
        busybox nslookup -type=srv web.default.svc | busybox grep -F '100 8000 web.default.svc.cluster.local' &&
        busybox nslookup -type=srv two.tcp.web.default.svc | busybox grep -F '100 8001 web.default.svc.cluster.local' &&
        busybox nslookup -type=srv _one._tcp.web.default.svc | busybox grep -F '100 8000 web.default.svc.cluster.local'
    """)
    pod("service-ports")
    completed("service-ports")
    api(services + "/web", method="DELETE")
    bundle('test "$(busybox wget -T 2 -qO- http://10.42.0.3:8081/)" = green && ! busybox wget -T 2 -qO- http://10.43.0.2:8000/')
    pod("last")
    completed("last")
    api(pods + "/green", method="DELETE")
