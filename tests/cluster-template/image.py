"""Build the offline echo fixture from the pinned static BusyBox."""
import hashlib
import json
from pathlib import Path
import sys
import tarfile

binary, out = map(Path, sys.argv[1:])
layer = out / "busybox.tar"
with tarfile.open(layer, "w") as archive, binary.open("rb") as stream:
    entry = tarfile.TarInfo("bin/busybox")
    entry.size = binary.stat().st_size
    entry.mode = 0o755
    archive.addfile(entry, stream)
(out / "config.json").write_text(json.dumps({
    "os": "linux", "architecture": "amd64", "config": {"Env": ["PATH=/bin"]},
}))
(out / "images.json").write_text(json.dumps({"local/echo:busybox": {
    "config": "config.json", "layers": [layer.name],
    "digest": hashlib.sha256(layer.read_bytes()).hexdigest(),
}}))
