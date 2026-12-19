"""Every branch must see its parent and none of its siblings' writes."""
from pathlib import Path
import sys

from client import Client

branch = sys.argv[1]
api = Client()
maps = "/api/v1/namespaces/seed/configmaps"
seed = api("/api/v1/namespaces/seed")
expected = {"token": Path("token").read_text().strip()}
assert expected["token"]
if branch == "original":
    assert not Path("version").exists()
else:
    expected["version"] = "2"
    assert Path("version").read_text() == seed["metadata"]["resourceVersion"]
assert seed["metadata"]["labels"]["token"] == expected["token"]
assert seed["metadata"]["labels"].get("version") == expected.get("version")
api(maps + "/branch", expected=404)
with Path("branch").open("x") as output:
    output.write(branch)
api(maps, "POST", {"metadata": {"name": "branch"}, "data": {"value": branch}}, 201)
assert api(maps + "/branch")["data"]["value"] == Path("branch").read_text()
print(f"{branch} restored seed {seed['metadata']['uid']} at version {seed['metadata']['resourceVersion']}")
