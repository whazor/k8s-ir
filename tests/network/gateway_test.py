"""Exercise the compiled routes against real eBPF Services on both protocols."""
from base64 import b64encode
import copy
import http.client
import os
from pathlib import Path
import ssl
import subprocess
import sys
import time
from urllib.parse import urlsplit

import yaml

from client import Client
from cluster import restore_images, running_server
from routes import compile_routes

server, openssl, routes, echo, tls_image, source = sys.argv[1:]
tmp = Path(os.environ["TEST_TMPDIR"])
listener = "envoy-gateway-system/dev-gateway/https-localhost"
doc = yaml.safe_load(Path(source).read_text())
for change in [{"matches": [{"path": {"type": "RegularExpression"}}]},
               {"filters": [{}]}, {"matches": [{"headers": []}]},
               {"backendRefs": [{"name": "other", "namespace": "other", "port": 80}]}]:
    invalid = copy.deepcopy(doc)
    invalid["spec"]["rules"][0].update(change)
    try:
        compile_routes([invalid], listener, {})
    except ValueError:
        continue
    raise AssertionError(change)


def certificate(name):
    cert, key = tmp / (name + ".crt"), tmp / (name + ".key")
    subprocess.run([openssl, "req", "-x509", "-newkey", "ed25519", "-noenc",
                    "-keyout", key, "-out", cert, "-subj", "/CN=" + name,
                    "-addext", "subjectAltName=DNS:" + name], check=True)
    return cert, key


front, key = certificate("localhost")
back, private = certificate("web.default.svc")
context = ssl.create_default_context(cafile=front)
env = dict(os.environ, K8S_IR_NETWORK="ebpf", K8S_IR_GATEWAY_CERT=str(front),
           K8S_IR_GATEWAY_KEY=str(key), K8S_IR_GATEWAY_ROUTES=str(Path(routes).absolute()))
invalid = subprocess.run([server], env=env, capture_output=True, timeout=5)
assert invalid.returncode == 1 and b"HTTPS gateway" in invalid.stderr, invalid
env["K8S_IR_GATEWAY_CA"] = str(back)
prefix = "/api/v1/namespaces/default/"


def request(path, host=None, body=None):
    connection = http.client.HTTPSConnection("localhost", gateway.port, context=context, timeout=5)
    try:
        headers = {"Host": host} if host else {}
        if body is not None:
            headers.update({"X-Forwarded-Proto": "http", "X-Forwarded-Client-Cert": "untrusted",
                            "Access-Control-Request-Method": "POST", "Example-Version": "v1", "Sec-Fetch-Site": "same-origin", "x-tsr-serverfn": "true"})
        connection.request("GET" if body is None else "POST", path, body=body, headers=headers)
        response = connection.getresponse()
        if body is not None:
            assert response.getheader("Access-Control-Allow-Methods") == "POST"
            assert response.getheader("x-tss-serialized") == "true"
        return response.status, response.read()
    finally:
        connection.close()


def ready(path):
    deadline = time.monotonic() + 6
    while True:
        status, body = request(path)
        if status == 200:
            return body
        if status != 502 or time.monotonic() > deadline:
            raise AssertionError((status, body, api(prefix + "pods"), api(prefix + f"pods/{service}/log")))
        time.sleep(.025)


store = tmp / "images"
restore_images(Path(echo) / "catalog.json", store, Path(tls_image) / "catalog.json")
with running_server(server, dict(env, K8S_IR_IMAGES=str(store))) as (proc, url):
    gateway = urlsplit(proc.stdout.readline().strip())
    assert gateway.scheme == "https" and gateway.hostname == "127.0.0.1" and gateway.port
    api = Client(url)
    assert request("/app/index.html")[0] == 503
    assert request("/application")[0] == 404
    assert request("/app/../escape")[0] == 400
    assert request("/app/%2f")[0] == 400
    assert request("/app", "other.localhost")[0] == 421
    # Both upstreams share one gateway and one set of Service hooks.
    for secure in [False, True]:
        ports = [{"port": port, "name": f"p{port}", "targetPort": 8080}
                 for port in ([443, 444] if secure else [80])]
        service = "secure" if secure else "web"
        service_spec = {"selector": {"app": service}, "ports": ports}
        if secure:
            # The gateway must find the IPv4 ClusterIP even when it is secondary.
            service_spec.update(ipFamilyPolicy="RequireDualStack", ipFamilies=["IPv6", "IPv4"])
        api(prefix + "services", "POST", {"metadata": {"name": service}, "spec": service_spec}, 201)
        if secure:
            api(prefix + "secrets", "POST", {"metadata": {"name": "tls"},
                "data": {"cert": b64encode(back.read_bytes()).decode(),
                         "key": b64encode(private.read_bytes()).decode()}}, 201)
            spec = {"containers": [{"name": "web", "image": "local/openssl",
                "args": ["s_server", "-accept", "8080", "-www", "-cert", "/tls/cert", "-key", "/tls/key"],
                "volumeMounts": [{"name": "tls", "mountPath": "/tls"}]}],
                "volumes": [{"name": "tls", "secret": {"secretName": "tls"}}]}
        else:
            spec = {"containers": [{"name": "web", "image": "local/echo:busybox",
                "command": ["/bin/busybox", "sh", "-ec",
                    "test -c /dev/null; busybox mkdir -p /tmp/app /tmp/cgi-bin; echo hello >/tmp/app/index.html; "
                    "busybox cat >/tmp/cgi-bin/check <<'SCRIPT'\n"
                    "#!/bin/busybox sh\n"
                    "printf \"Content-Type: text/plain\\r\\nx-tss-serialized: true\\r\\nAccess-Control-Allow-Methods: $HTTP_ACCESS_CONTROL_REQUEST_METHOD\\r\\n\\r\\n\"\n"
                    "echo \"$REQUEST_METHOD $QUERY_STRING $HTTP_X_FORWARDED_PROTO $HTTP_HOST $HTTP_SEC_FETCH_SITE $HTTP_X_TSR_SERVERFN $HTTP_EXAMPLE_VERSION $HTTP_X_FORWARDED_CLIENT_CERT\"\n"
                    "busybox cat\nSCRIPT\n"
                    "busybox chmod 755 /tmp/cgi-bin/check; "
                    "exec busybox httpd -f -p 8080 -h /tmp"]}]}
        api(prefix + "pods", "POST", {"metadata": {"name": service, "labels": {"app": service}}, "spec": spec}, 201)
        if secure:
            assert b"s_server" in ready("/secure")
            assert request("/wrong")[0] == 502
            assert b"s_server" in request("/secure")[1]
        else:
            assert ready("/app/index.html?check=1") == b"hello\n"
            assert request("/app/", "LOCALHOST") == (200, b"hello\n")
            echoed = request("/cgi-bin/check?q=1", body=b"payload")
            assert echoed == (200, f"POST q=1 https localhost:{gateway.port} same-origin true v1 \npayload".encode()), echoed
            assert request("/app/exact")[0] == 503
            assert request("/app/nested/child")[0] == 503
            api(prefix + "services/web", "DELETE")
            assert request("/app/index.html")[0] == 503
    for name in ("web", "secure"):
        api(prefix + "pods/" + name, "DELETE", {"gracePeriodSeconds": 0})
    api.close()
    print("Verified HTTP and HTTPS upstreams through eBPF Services", flush=True)
