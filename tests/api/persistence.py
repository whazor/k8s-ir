"""Verify the writer lock and persistence across three server launches."""
from contextlib import closing, contextmanager
import os
from pathlib import Path
import subprocess
import sys

from client import Client
from cluster import running_server

server = sys.argv[1]
tmp = Path(os.environ["TEST_TMPDIR"])


@contextmanager
def cluster(env):
    with running_server(server, env) as (_, url), closing(Client(url)) as api:
        assert api("/readyz") == b"ok"
        yield api


def persistence():
    database = tmp / "state.db"
    env = dict(os.environ, K8S_IR_DB=str(database))
    path = "/api/v1/namespaces/example/configmaps"
    with cluster(env) as api:
        api("/api/v1/namespaces", "POST", {"metadata": {"name": "example"}}, 201)
        doc = api(path, "POST", {"metadata": {"name": "state"}, "data": {"a": "b"}}, 201)
        assert database.stat().st_mode & 0o077 == 0
        competing = subprocess.run([server], env=env, capture_output=True, timeout=3)
        assert competing.returncode and b"locked" in competing.stderr, competing
    with cluster(env) as api:
        assert api(path + "/state") == doc
        api(path + "?watch=true&resourceVersion=1", expected=410)
        updated = api(path + "/state", "PATCH", {"data": {"a": "c"}})
        assert int(updated["metadata"]["resourceVersion"]) > int(doc["metadata"]["resourceVersion"])
        api(path + "/state", "PUT", doc, 409)
        api("/api/v1/namespaces/example", "DELETE")
    with cluster(env) as api:
        api(path + "/state", expected=404)
        assert not api("/api/v1/configmaps")["items"]

persistence()
