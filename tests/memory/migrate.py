"""Check the first restore, then save an updated object and a file together."""
from pathlib import Path

from client import Client

api = Client()
path = "/api/v1/namespaces/seed"
token = Path("token").read_text().strip()
assert api(path)["metadata"]["labels"]["token"] == token
updated = api(path, "PATCH", {"metadata": {"labels": {"version": "2"}}})
Path("version").write_text(updated["metadata"]["resourceVersion"])
api.close()
