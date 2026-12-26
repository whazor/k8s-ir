"""Materialize a Bazel-pinned Linux image catalog into a private, offline store."""
from contextlib import contextmanager, nullcontext
import gzip
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import subprocess
import sys
import tempfile
import tarfile


@contextmanager
def _decompressed(blob):
    with blob.open("rb", buffering=0) as source:
        magic = source.read(4)
        source.seek(0)
        if magic == b"\x28\xb5\x2f\xfd":
            with subprocess.Popen(["zstd", "-dc"], stdin=source, stdout=subprocess.PIPE) as proc:
                yield proc.stdout
                if proc.wait():
                    raise ValueError(f"cannot decompress {blob}")
        elif magic.startswith(b"\x1f\x8b"):
            with gzip.GzipFile(fileobj=source) as stream:
                yield stream
        else:
            yield source


def cache_layer(blob, destination, diff_id):
    """Stream one OCI layer into a private directory. Verify any supplied DiffID before publishing."""
    digest = hashlib.sha256()
    members = []
    with tempfile.TemporaryDirectory(dir=destination.parent) as temp:
        path = Path(temp)
        with _decompressed(blob) as source:
            class Reader:
                def read(self, size):
                    data = source.read(size)
                    digest.update(data)
                    return data

            reader = Reader()
            with tarfile.open(fileobj=reader, mode="r|", bufsize=256 * 1024) as archive:
                for index, entry in enumerate(archive):
                    # An entry can replace an earlier file at the same path. Preserve archive order.
                    members.append((entry.name, entry.type.decode("latin1"), entry.linkname))
                    if entry.isfile():
                        dst = path / str(index)
                        with archive.extractfile(entry) as src, dst.open("xb") as out:
                            shutil.copyfileobj(src, out)
                        dst.chmod(entry.mode & 0o777)
            # DiffIDs include the padding after the last tar entry.
            while reader.read(256 * 1024):
                pass
        if diff_id is not None and "sha256:" + digest.hexdigest() != diff_id:
            raise ValueError(f"OCI layer digest mismatch for {diff_id}")
        (path / "members.json").write_text(json.dumps(members))
        path.rename(destination)
        return digest.digest()


def _cached_members(layer):
    for name, kind, linkname in json.loads((layer / "members.json").read_text()):
        entry = tarfile.TarInfo(name)
        entry.type = kind.encode("latin1")
        entry.linkname = linkname
        yield entry


def unpack(root, layers):
    """Materialize ordered tar archives or verified, unpacked layer directories."""
    # Create symlinks last. No layer writes through an image-provided symlink.
    links = {}

    def path(name):
        key = PurePosixPath(name)
        if key.is_absolute() or ".." in key.parts:
            raise ValueError(f"unsafe layer member {name!r}")
        return root / key

    def discard(target):
        links.pop(target, None)
        if target.is_dir():
            # Descendants can only exist below a materialized directory.
            # Avoid scanning every deferred symlink for every regular file.
            for name in list(links):
                if name.is_relative_to(target):
                    del links[name]
            shutil.rmtree(target)
        elif target.exists():
            target.unlink()

    for blob in layers:
        with (nullcontext() if blob.is_dir() else tarfile.open(blob)) as stream:
            entries = stream.getmembers() if stream else list(_cached_members(blob))
            for entry in entries:
                dst = path(entry.name)
                if dst.name == ".wh..wh..opq":
                    discard(dst.parent)
                elif dst.name.startswith(".wh."):
                    original = dst.name[4:]
                    if original in ("", ".", ".."):
                        raise ValueError("bad whiteout")
                    discard(dst.with_name(original))
            for index, entry in enumerate(entries):
                dst = path(entry.name)
                if dst.name.startswith(".wh.") or dst == root:
                    continue
                dst.parent.mkdir(parents=True, exist_ok=True)
                if entry.isdir() and dst.is_dir():
                    continue
                discard(dst)
                if entry.isdir():
                    dst.mkdir()
                elif entry.isfile():
                    if stream is None:
                        os.link(blob / str(index), dst)
                    else:
                        with stream.extractfile(entry) as src, dst.open("xb") as out:
                            shutil.copyfileobj(src, out)
                        dst.chmod(entry.mode & 0o777)
                elif entry.ischr() and dst.parent == root / "dev":
                    # crun mounts a private /dev. Never create image devices on the host.
                    continue
                elif entry.issym():
                    links[dst] = entry.linkname
                elif entry.islnk():
                    os.link(path(entry.linkname), dst)
                else:
                    raise ValueError(f"unsupported layer member {entry.name!r}")
    for dst, target in links.items():
        dst.symlink_to(target)


def prepare(index, store, only=None, *, snapshot=False):
    if not store.is_absolute():
        raise ValueError("use an absolute, new directory")
    store.mkdir(mode=0o700)
    arch = {"aarch64": "arm64", "x86_64": "amd64"}[os.uname().machine]
    images = {}
    for ref, parts in json.loads(index.read_text()).items():
        if only and ref != only:
            continue
        image = json.loads((index.parent / parts["config"]).read_text())
        if (image["os"], image["architecture"]) != ("linux", arch):
            raise ValueError(f"expected linux/{arch} image for {ref}")
        images[ref] = (parts["digest"], image["config"])
        root = store / parts["digest"]
        root.mkdir()
        unpack(root, [index.parent / part for part in parts["layers"]])
    if only and only not in images:
        raise ValueError(f"unknown image {only}")
    write_catalog(store, images, snapshot=snapshot)


def write_catalog(store, images, *, snapshot):
    """Describe prepared image roots for the rootless Pod runtime."""
    (store / "scratch").mkdir(mode=0o700)
    resolver = store / "resolv.conf"
    resolver.write_text("nameserver 10.42.0.1\noptions attempts:1 timeout:2\n")
    catalog = {}
    for ref, (digest, config) in images.items():
        uid, _, gid = (config.get("User") or "0").partition(":")
        spec = {
            "ociVersion": "1.1.0",
            "root": {"path": "scratch/root" if snapshot else str(store / "scratch" / "root"), "readonly": False},
            "process": {"cwd": config.get("WorkingDir") or "/", "user": {"uid": int(uid), "gid": int(gid or 0)},
                        "noNewPrivileges": True, "capabilities": {}},
            "mounts": [
                {"type": "tmpfs", "source": "tmpfs", "destination": "/dev", "options": ["nosuid", "mode=0755", "size=1m"]},
                {"type": "proc", "source": "proc", "destination": "/proc", "options": ["nosuid", "nodev", "noexec"]},
                {"type": "tmpfs", "source": "tmpfs", "destination": "/tmp", "options": ["nosuid", "nodev", "mode=1777", "size=64m"]},
                {"type": "bind", "source": "resolv.conf" if snapshot else str(resolver), "destination": "/etc/resolv.conf",
                 "options": ["bind", "ro", "nodev", "nosuid", "noexec"]},
            ],
            "linux": {
                "namespaces": [{"type": t} for t in ("user", "pid", "mount", "ipc", "uts")],
                "uidMappings": [{"containerID": 0, "hostID": 0, "size": 1}],
                "gidMappings": [{"containerID": 0, "hostID": 0, "size": 1}],
            },
        }
        catalog[ref] = dict(spec=spec, digest="sha256:" + digest,
                            entrypoint=config.get("Entrypoint") or [], cmd=config.get("Cmd") or [],
                            env=config.get("Env") or [])
    (store / "catalog.json").write_text(json.dumps(catalog))


if __name__ == "__main__":
    if sys.argv[1] == "--snapshot":
        prepare(Path(sys.argv[2]), Path(sys.argv[3]).absolute(), snapshot=True)
    else:
        prepare(Path(sys.argv[1]), Path(sys.argv[2]), *sys.argv[3:])
