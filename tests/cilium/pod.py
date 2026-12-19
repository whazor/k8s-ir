"""Only the private guest enters Pod namespaces. Each probe uses the same
network namespace and cgroup as the container, including the BPF hooks."""

import contextlib
import http.client
import os
import socket
import ssl
import struct
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


@contextlib.contextmanager
def inside(pid):
    original = os.open("/proc/self/ns/net", os.O_RDONLY)
    try:
        Path(os.environ["K8S_IR_CGROUP"], "cgroup.procs").write_text("0")
        with open(f"/proc/{pid}/ns/net", "rb", buffering=0) as ns:
            os.setns(ns.fileno())
        yield
    finally:
        os.setns(original)
        Path("/sys/fs/cgroup/cgroup.procs").write_text("0")
        os.close(original)


class Echo(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", "4")
        self.end_headers()
        self.wfile.write(b"echo")

    do_POST = do_GET

    def log_message(self, *args):
        pass


def serve(ip, port, tls=False):
    httpd = HTTPServer((ip, port), Echo)
    if tls:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain("/crt.pem", "/key.pem")
        httpd.socket = ctx.wrap_socket(httpd.socket, server_side=True)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()


def request(pid, ip, port, path="/", method="GET", headers=None, tls=False):
    with inside(pid):
        sock = socket.socket()
        sock.settimeout(4)
        try:
            sock.connect((ip, port))
        except PermissionError:
            sock.close()
            return "denied"
        if tls:
            ctx = ssl.create_default_context(cafile="/crt.pem")
            sock = ctx.wrap_socket(sock, server_hostname="auth.test")
        conn = http.client.HTTPConnection("auth.test", port)
        conn.sock = sock
        try:
            conn.request(method, path, headers=headers or {})
            res = conn.getresponse()
            body = res.read()
            if res.status == 200:
                assert body == b"echo", body
            return res.status
        finally:
            conn.close()


def query(pid, name):
    with inside(pid), socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.settimeout(3)
        labels = b"".join(bytes([len(x)]) + x.encode() for x in name.split("."))
        q = struct.pack("!6H", 123, 256, 1, 0, 0, 0) + labels + b"\0\0\1\0\1"
        try:
            sock.sendto(q, ("10.42.0.1", 53))
        except PermissionError:
            return "denied"
        result = sock.recv(2048)
        return result[3] & 15, socket.inet_ntoa(result[-4:])


def external():
    # A fake Internet reachable only inside the VM's original namespace.
    import subprocess

    subprocess.run(["ip", "addr", "add", "192.0.2.10/32", "dev", "lo"], check=True)
    subprocess.run(["ip", "addr", "add", "192.0.2.11/32", "dev", "lo"], check=True)
    serve("192.0.2.11", 443)
    serve("192.0.2.10", 443)
    serve("192.0.2.10", 80)
    upstream = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    upstream.bind(("192.0.2.10", 53))

    def dns():
        first = True
        while True:
            q, peer = upstream.recvfrom(1024)
            reply = q[:2] + struct.pack("!5H", 0x8180, 1, 1, 0, 0) + q[12:]
            ip = "192.0.2.10" if first else "192.0.2.11"
            first = False
            reply += struct.pack("!HHHIH", 0xC00C, 1, 1, 4, 4) + socket.inet_aton(ip)
            upstream.sendto(reply, peer)

    threading.Thread(target=dns, daemon=True).start()
