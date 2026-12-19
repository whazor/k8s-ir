"""HTTP assertions for tests using the disposable cluster."""
import http.client
import json
import os
from pathlib import Path
import ssl
from urllib.parse import urlsplit


class Client:
    def __init__(self, url=None):
        target = urlsplit(url or os.environ["K8S_IR_URL"])
        if target.scheme == "https":
            config = json.loads(Path(os.environ["KUBECONFIG"]).read_text())
            ca = config["clusters"][0]["cluster"]["certificate-authority"]
            self.connection = http.client.HTTPSConnection(target.netloc, timeout=5,
                                                          context=ssl.create_default_context(cafile=ca))
        else:
            self.connection = http.client.HTTPConnection(target.netloc, timeout=5)

    def close(self):
        self.connection.close()

    def __call__(self, path, method="GET", body=None, expected=200, token=None, accept=None):
        if isinstance(body, bytes):
            data = body
            headers = {"Content-Type": "application/vnd.kubernetes.protobuf"}
        else:
            data = json.dumps(body) if body is not None else None
            headers = {"Content-Type": "application/json"}
        if accept:
            headers["Accept"] = accept
        if token:
            headers["Authorization"] = "Bearer " + token
        self.connection.request(method, path, data, headers)
        res = self.connection.getresponse()
        raw = res.read()
        assert res.status == expected, (path, method, res.status, raw)
        return raw if res.getheader("Content-Type") == "text/plain" or raw == b"ok" or res.status in (401, 403) else json.loads(raw)
