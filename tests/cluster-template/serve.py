"""Browser bridge shared by the rendered fixture and the live Flux release."""
import os


def enter_network(pid):
    # The privileged server creates only a network namespace. The connect
    # hook is scoped to the Pod cgroup, so a client must join it as well.
    ebpf = os.environ.get("K8S_IR_NETWORK") == "ebpf"
    if ebpf:
        with open(os.path.join(os.environ["K8S_IR_CGROUP"], "cgroup.procs"), "w") as procs:
            procs.write("0")
    for ns in (("net",) if ebpf else ("user", "net")):
        with open(f"/proc/{pid}/ns/{ns}", "rb", buffering=0) as handle:
            os.setns(handle.fileno())


def serve(service, pid, port):
    """Expose just the demo page on loopback, forwarding GETs to the ClusterIP."""
    from http.client import HTTPConnection
    from http.server import BaseHTTPRequestHandler, HTTPServer

    class Page(BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path != "/":
                self.send_error(404)
                return
            backend = HTTPConnection(service["clusterIP"], service["ports"][0]["port"], timeout=3)
            try:
                backend.request("GET", "/", headers={"Accept": "*/*"})
                response = backend.getresponse()
                body = response.read()
            except OSError:
                self.send_error(502)
                return
            finally:
                backend.close()
            self.send_response(response.status)
            self.send_header("Content-Type", response.getheader("Content-Type", "application/octet-stream"))
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    # Keep the host listener open while entering the rootless cluster for outbound sockets.
    with HTTPServer(("127.0.0.1", port), Page) as http:
        enter_network(pid)
        print(f"Serving echo on http://127.0.0.1:{port}", flush=True)
        http.serve_forever()
