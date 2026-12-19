"""Shared client and pinned image references for independent Pod tests."""
import json
import os
from pathlib import Path

from client import Client

api = Client()
store = Path(os.environ["K8S_IR_IMAGES"])
path = "/api/v1/namespaces/default/pods"
catalog = json.loads((store / "catalog.json").read_text())
busybox = next(name for name in catalog if "/busybox:" in name)
pause = next(name for name in catalog if "/pause:" in name)
agnhost = next(name for name in catalog if "/agnhost:" in name)
