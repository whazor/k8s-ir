"""Build the offline echo fixture from the static BusyBox."""
import hashlib
import json
from pathlib import Path
import sys
import tarfile

binary, out = map(Path, sys.argv[1:3])
layer = out / "busybox.tar"
with tarfile.open(layer, "w") as archive, binary.open("rb") as stream:
    entry = tarfile.TarInfo("bin/busybox")
    entry.size = binary.stat().st_size
    entry.mode = 0o755
    archive.addfile(entry, stream)
    # Alpine base layers include device nodes even for unprivileged containers.
    device = tarfile.TarInfo("dev/null")
    device.type = tarfile.CHRTYPE
    device.devmajor, device.devminor = 1, 3
    archive.addfile(device)
digest = hashlib.sha256(layer.read_bytes()).hexdigest()
(out / "config.json").write_text(json.dumps({
    "os": "linux", "architecture": sys.argv[3],
    "rootfs": {"type": "layers", "diff_ids": ["sha256:" + digest]},
    "config": {"Env": ["PATH=/bin"], "Cmd": ["/bin/busybox", "echo", "Hello, world!"]},
}))
(out / "images.json").write_text(json.dumps({"local/echo:busybox": {
    "config": "config.json", "layers": [layer.name],
    "digest": digest,
}}))
