"""The initial snapshot ends with a bookmark even for empty selectors."""
import json
from client import Client

api = Client()
path = "/api/v1/namespaces/default/configmaps"
query = "?watch=true&sendInitialEvents=true&allowWatchBookmarks=true&resourceVersionMatch=NotOlderThan"
obj = api(path, "POST", {"metadata": {"name": "sample"}}, 201)
rv = obj["metadata"]["resourceVersion"]
for name in ("missing", "sample"):
    watch = Client().connection
    watch.request("GET", path + query + "&resourceVersion=" + rv + "&fieldSelector=metadata.name%3D" + name)
    stream = watch.getresponse()
    assert stream.status == 200
    if name == "sample":
        assert json.loads(stream.readline()) == {"type": "ADDED", "object": obj}
    event = json.loads(stream.readline())
    assert event["type"] == "BOOKMARK", event
    meta = event["object"]["metadata"]
    assert meta["annotations"]["k8s.io/initial-events-end"] == "true"
    assert meta["resourceVersion"] == rv
    if name == "sample":
        updated = api(path + "/sample", "PATCH", {"data": {"k": "v"}})
        assert json.loads(stream.readline()) == {"type": "MODIFIED", "object": updated}
    stream.close()
    watch.close()
