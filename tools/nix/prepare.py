"""Prepare a trusted, already realized nix-snapshotter image for rootless crun."""
import hashlib
import io
import json
import os
from pathlib import Path
import re
import sys
import tarfile


def store_path(value):
    if not re.fullmatch(r"/nix/store/[0-9a-z]{32}-[a-zA-Z0-9._+?=-]+", value):
        raise ValueError(f"not a Nix store object: {value}")
    path = Path(value)
    if not path.exists() or path.is_symlink():
        raise ValueError(f"expected a realized, non-symlink store object: {path}")
    return path


def prepare(image, bundle):
    with tarfile.open(store_path(image)) as archive:
        def blob(desc):
            algo, digest = desc["digest"].split(":")
            if algo != "sha256" or not re.fullmatch("[0-9a-f]{64}", digest):
                raise ValueError("expected SHA256 OCI digest")
            data = archive.extractfile("blobs/sha256/" + digest).read()
            if hashlib.sha256(data).hexdigest() != digest or len(data) != desc["size"]:
                raise ValueError("OCI digest or size mismatch")
            return data

        entry, = json.load(archive.extractfile("index.json"))["manifests"]
        manifest = json.loads(blob(entry))
        layer, = manifest["layers"]
        closure = store_path(layer["annotations"]["containerd.io/snapshot/nix-closure"])
        paths = [store_path(p) for p in (closure / "store-paths").read_text().splitlines()]
        config = json.loads(blob(manifest["config"]))
        arch = {"aarch64": "arm64", "x86_64": "amd64"}[os.uname().machine]
        if (config["os"], config["architecture"]) != ("linux", arch):
            raise ValueError(f"expected linux/{arch}")
        settings = config["config"]
        if settings.get("User", "0") not in ("", "0", "root"):
            raise ValueError("only namespace uid 0 is supported")
        args = settings.get("Entrypoint", []) + settings.get("Cmd", [])
        if not args or not any(Path(args[0]).is_relative_to(p) for p in paths):
            raise ValueError("expected an absolute executable in the closure")
        bundle.mkdir(mode=0o700)
        root = bundle / "rootfs"
        root.mkdir()
        (root / "dev").mkdir()
        (root / "proc").mkdir()
        with tarfile.open(fileobj=io.BytesIO(blob(layer))) as fs:
            fs.extractall(root, filter="data")

    spec = {
        "ociVersion": "1.1.0", "root": {"path": "rootfs", "readonly": True},
        "process": {"args": args, "env": settings.get("Env", []),
                    "user": {"uid": 0, "gid": 0}, "noNewPrivileges": True,
                    "cwd": settings.get("WorkingDir") or "/"},
        "mounts": [{"type": "bind", "source": str(p), "destination": str(p),
                    "options": ["bind", "ro", "nosuid", "nodev"]} for p in paths] +
                  [{"type": "tmpfs", "source": "tmpfs", "destination": "/dev",
                    "options": ["nosuid", "mode=0755", "size=1m"]},
                   {"type": "proc", "source": "proc", "destination": "/proc",
                    "options": ["nosuid", "nodev", "noexec"]}],
        "linux": {
            "namespaces": [{"type": t} for t in ("user", "pid", "mount", "network", "ipc", "uts")],
            "uidMappings": [{"containerID": 0, "hostID": os.getuid(), "size": 1}],
            "gidMappings": [{"containerID": 0, "hostID": os.getgid(), "size": 1}],
        },
    }
    (bundle / "config.json").write_text(json.dumps(spec))
    # The launcher enters the Pod network before crun, as cluster uid and gid 0.
    linux = spec["linux"]
    linux["namespaces"] = [ns for ns in linux["namespaces"] if ns["type"] != "network"]
    linux["uidMappings"][0]["hostID"] = linux["gidMappings"][0]["hostID"] = 0
    resolver = bundle.absolute() / "resolv.conf"
    resolver.write_text("nameserver 10.42.0.1\noptions attempts:1 timeout:2\n")
    spec["mounts"].append({"type": "bind", "source": str(resolver), "destination": "/etc/resolv.conf",
                           "options": ["bind", "ro", "nosuid", "nodev", "noexec"]})
    (bundle / "network.json").write_text(json.dumps(spec))
    (bundle / "image").write_text("nix:0" + image)
    print("nix:0" + image)


if __name__ == "__main__":
    prepare(sys.argv[1], Path(sys.argv[2]))
