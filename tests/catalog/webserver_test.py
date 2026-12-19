import time
from fixture import agnhost, api, path

api(path, "POST", {"metadata": {"name": "webserver"}, "spec": {"containers": [
    {"name": "webserver", "image": agnhost, "args": ["test-webserver"]},
]}}, 201)
time.sleep(0.5)
webserver = path + "/webserver"
state = api(webserver)["status"]
assert state["phase"] == "Running", (state, api(webserver + "/log"))
api(webserver, "DELETE")
