"""Store OverlayFS changes as portable, ordered Bazel volume layers."""
from contextlib import ExitStack
import errno
import fcntl
import gzip
import hashlib
import json
import os
from pathlib import Path
import stat
import struct
import sys
import tarfile
import tempfile

import overlay

DEPTH = "k8s-ir.depth"
WHITEOUT = "k8s-ir.whiteout"
OPAQUE = "k8s-ir.opaque"
DELTA = "k8s-ir.blocks-v1"
BLOCK = 4096
OFFSET = struct.Struct("<Q")


def basis(parents, name):
    # A compression base only. Even a file hidden by an opaque directory
    # is safe to use because replay writes a complete new regular file.
    for layer in reversed(parents):
        path = layer / name
        if path.is_file():
            return path
    return None


def add_delta(archive, member, path, previous):
    # v1 stores (offset, 4 KiB block) records, with a short final block
    # at EOF. Bound memory even for PostgreSQL's 1 GiB relation segments.
    digest = hashlib.sha256()
    with previous.open("rb") as old, path.open("rb") as new, tempfile.SpooledTemporaryFile(max_size=1 << 20) as patch:
        for offset in range(0, member.size, BLOCK):
            block = new.read(BLOCK)
            digest.update(block)
            if block != old.read(len(block)):
                patch.write(OFFSET.pack(offset))
                patch.write(block)
                if patch.tell() >= member.size:
                    return False
        member.pax_headers[DELTA] = f"{member.size}:{digest.hexdigest()}"
        member.size = patch.tell()
        patch.seek(0)
        archive.addfile(member, patch)
    return True


def apply_delta(archive, member, path, previous):
    length, expected = member.pax_headers[DELTA].split(":")
    length = int(length)
    if not previous or length < 0 or length > previous.stat().st_size + member.size:
        raise ValueError(f"invalid volume base or length: {member.name}")
    path.parent.mkdir(parents=True, exist_ok=True)
    with previous.open("rb") as old, path.open("x+b") as new, archive.extractfile(member) as patch:
        try:
            fcntl.ioctl(new, fcntl.FICLONE, old.fileno())
        except OSError as exc:
            if exc.errno not in (errno.EOPNOTSUPP, errno.EXDEV, errno.ENOTTY, errno.EINVAL):
                raise
            # A truncated relation may have a much larger parent.
            while new.tell() < length:
                data = old.read(min(length - new.tell(), 1 << 20))
                if not data:
                    break
                new.write(data)
        new.truncate(length)
        end = 0
        while raw := patch.read(OFFSET.size):
            offset, = OFFSET.unpack(raw)
            if offset < end or offset >= length or offset % BLOCK:
                raise ValueError(f"invalid volume block: {member.name}")
            end = min(offset + BLOCK, length)
            block = patch.read(end - offset)
            if len(block) != end - offset:
                raise ValueError(f"incomplete volume block: {member.name}")
            new.seek(offset)
            new.write(block)
        new.seek(0)
        if hashlib.file_digest(new, "sha256").hexdigest() != expected:
            raise ValueError(f"volume content mismatch: {member.name}")
    path.chmod(member.mode)
    os.utime(path, (member.mtime, member.mtime))


def snapshot(root, output, depth, parents=(), view=None):
    def encode(member):
        # Encode kernel whiteouts as empty files, never as device nodes.
        if member.ischr() and member.devmajor == member.devminor == 0:
            member.type = tarfile.REGTYPE
            member.pax_headers[WHITEOUT] = "1"
            # TarFile.add would try to open the original character device.
            archive.addfile(member.replace(deep=False, uid=0, gid=0, uname="", gname="", mtime=0, mode=0o600))
            return None
        elif member.isdir():
            path = root / member.name
            if "user.overlay.opaque" in os.listxattr(path) and os.getxattr(path, "user.overlay.opaque") == b"y":
                member.pax_headers[OPAQUE] = "1"
        elif not member.isreg():
            raise ValueError(f"unsupported volume member: {member.name}")
        member = member.replace(deep=False, uid=0, gid=0, uname="", gname="", mtime=0, mode=member.mode & 0o777)
        if member.isreg():
            # Walk the upper for metadata, but read through FUSE while it
            # still knows which pages are inherited from the immutable base.
            path = (view or root) / member.name
            if member.size >= BLOCK:
                previous = basis(parents, member.name)
                if previous and add_delta(archive, member, path, previous):
                    return None
            if view:
                with path.open("rb") as source:
                    archive.addfile(member, source)
                return None
        return member

    with open(output, "wb") as raw, gzip.GzipFile("", "wb", 1, fileobj=raw, mtime=0) as stream:
        with tarfile.open(fileobj=stream, mode="w|", pax_headers={DEPTH: str(depth)}) as archive:
            archive.add(root, arcname=".", filter=encode)
    print(f"volume {Path(output).name}: cached={Path(output).stat().st_size} bytes")


def unpack(seed, root, parents=()):
    root.mkdir(mode=0o700)
    markers = []

    def decode(member, dest):
        if not (member.isdir() or member.isreg()):
            raise ValueError(f"unsupported volume member: {member.name}")
        if Path(member.name).is_absolute() or ".." in Path(member.name).parts:
            raise ValueError(f"unsafe volume path: {member.name}")
        if WHITEOUT in member.pax_headers or OPAQUE in member.pax_headers:
            markers.append((root / member.name, member.isdir()))
        member = tarfile.tar_filter(member.replace(deep=False, uid=None, gid=None, uname=None, gname=None), dest)
        if DELTA in member.pax_headers:
            if not member.isreg():
                raise ValueError(f"invalid volume delta: {member.name}")
            apply_delta(archive, member, root / member.name, basis(parents, member.name))
            return None
        return member

    with tarfile.open(seed, "r:gz") as archive:
        depth = int(archive.pax_headers[DEPTH])
        archive.extractall(root, filter=decode)
    # Linux accepts regular-file whiteouts in read-only lower layers.
    for path, directory in markers:
        if directory:
            os.setxattr(path, "user.overlay.opaque", b"y")
        else:
            path.chmod(0o600)
            os.setxattr(path, "user.overlay.whiteout", b"y")
            if "user.overlay.opaque" not in os.listxattr(path.parent):
                os.setxattr(path.parent, "user.overlay.opaque", b"x")
    return depth, root


def size(*roots):
    logical = allocated = files = 0
    for path in (p for root in roots for p in root.rglob("*")):
        info = path.lstat()
        allocated += info.st_blocks * 512
        if stat.S_ISREG(info.st_mode):
            logical += info.st_size
            files += 1
    return f"{logical} bytes ({allocated} allocated, {files} files)"


def report(claim, root, upper):
    print(f"volume {claim}: merged={size(root)}, upper={size(upper)}", flush=True)


def layer_cache():
    """Share immutable expansions between workers and tests in this output base."""
    if os.environ.get("K8S_IR_UNPACK") == "always":
        return None
    for path in Path(os.environ.get("TEST_SRCDIR", ".")).resolve().parents:
        if path.name == "execroot" and (path.parent / "DO_NOT_BUILD_HERE").is_file():
            return path.parent / "k8s-ir-layers-v1"
    return None


def cached_layer(seed, link, cache, parents):
    # Bazel tree artifacts normalize modes and lose overlay xattrs. Publish
    # complete local lowerdirs atomically, retaining both across test runs.
    with open(seed, "rb") as source:
        key = hashlib.file_digest(source, "sha256").hexdigest()
    entry = cache / key
    if not entry.exists():
        with tempfile.TemporaryDirectory(dir=cache) as tmp:
            depth, _ = unpack(seed, Path(tmp) / "root", parents)
            (Path(tmp) / "depth").write_text(str(depth))
            try:
                Path(tmp).rename(entry)
            except OSError as exc:
                if exc.errno not in (errno.ENOTEMPTY, errno.EEXIST):
                    raise
    link.symlink_to(entry / "root")


def mount_claims(stack, store, seeds, cache=None, report_sizes=False, volume_parents=None, cow=None):
    if not seeds:
        return {}
    overlay.isolate()
    if cow:
        backing = store / "backing"
        shared = store / "cow"
        backing.mkdir(mode=0o700)
        shared.mkdir(mode=0o700)
    scratch = store
    if cache:
        cache.mkdir(mode=0o700, parents=True, exist_ok=True)
        # OverlayFS can reflink on copy-up when both sides share a filesystem.
        if not cow and cache.stat().st_dev != store.stat().st_dev:
            scratch = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=cache)))
    sources, layers, depths, mirrors = {}, {}, {}, {}
    for index, (claim, archives) in enumerate(seeds.items()):
        # $(locations) in a test expands to space-separated runfile paths.
        if isinstance(archives, str):
            archives = archives.split()
        # Bazel's locations can arrive out of order. Resolve depths before
        # extracting any block deltas, including on a cold local cache.
        for seed in archives:
            if seed not in depths:
                with tarfile.open(seed, "r:gz") as archive:
                    depths[seed] = int(archive.pax_headers[DEPTH])
        ordered = sorted(archives, key=depths.get)
        if not ordered or [depths[s] for s in ordered] != list(range(len(ordered))):
            raise ValueError(f"missing or duplicate layers for {claim}")
        chain = []
        for seed in ordered:
            if seed not in layers:
                path = store / f"lower-{len(layers)}"
                if cache:
                    cached_layer(seed, path, cache, chain)
                else:
                    unpack(seed, path, chain)
                layers[seed] = path
                if cow:
                    mirrors[seed] = overlay.sparse_layer(path, store / f"sparse-{len(mirrors)}")
            chain.append(layers[seed])
        if volume_parents is not None:
            volume_parents[claim] = chain
        # Keep new_volume's fixed /vol-XXXXXX suffix for pinned subPaths.
        root = store / f"vol-{index:06d}"
        upper, work = scratch / f"upper-{index}", scratch / f"work-{index}"
        for path in (root, upper, work):
            path.mkdir(mode=0o700)
        if cow:
            private = backing / root.name
            private.mkdir(mode=0o700)
            overlay.mount(stack, store, [mirrors[s] for s in ordered], upper, work, private)
        else:
            overlay.mount(stack, store, chain, upper, work, root)
        sources[claim] = str(root)
    if cow:
        # Mount after every backing overlay is ready. ExitStack removes the
        # individual binds before stopping FUSE and releasing the overlays.
        overlay.mount_cow(stack, cow, backing, shared)
        for path in sources.values():
            root = Path(path)
            overlay.bind(stack, shared / root.name, root)
    if report_sizes:
        for index, (claim, path) in enumerate(sources.items()):
            stack.callback(report, claim, Path(path), scratch / f"upper-{index}")
        footprint = size(*layers.values())
        print(f"volume store: {len(layers)} layers ({footprint}), {len(sources)} private mounts", flush=True)
    return sources


def restore(stack, store, seeds, volume_parents=None):
    catalog = store / "catalog.json"
    images = json.loads(catalog.read_text())
    if ref := os.environ.get("K8S_IR_PROCESS_IMAGE"):
        # Only the explicit operation receives these namespaced capabilities.
        spec = images[ref]["spec"]
        caps = ["CAP_CHECKPOINT_RESTORE", "CAP_SYS_PTRACE", "CAP_SETPCAP", "CAP_NET_ADMIN"]
        spec["process"]["capabilities"] = {k: caps for k in ("effective", "permitted", "bounding")}
        spec["mounts"].append({"type": "bind", "source": "/nix/store", "destination": "/nix/store",
                               "options": ["bind", "ro", "nosuid", "nodev"]})
    cache = layer_cache() if os.environ.get("K8S_IR_WORKER") else None
    images["@claims"] = mount_claims(stack, store, seeds, cache, report_sizes=True, volume_parents=volume_parents,
                                    cow=os.environ.get("K8S_IR_COW"))
    catalog.write_text(json.dumps(images))


def main():
    with tempfile.TemporaryDirectory() as tmp:
        if sys.argv[1] == "empty":
            snapshot(Path(tmp), sys.argv[2], 0)
        else:
            import cluster
            config = json.loads(sys.argv[1])
            if config.get("process"):
                os.environ["K8S_IR_PROCESS_IMAGE"] = config["image"]
            if config.get("snapshot"):
                os.environ["K8S_IR_SNAPSHOT"] = config["snapshot"]
            os.environ.update(TEST_TMPDIR=tmp, K8S_IR_VOLUMES=json.dumps(config["seeds"]),
                              K8S_IR_ONLY_IMAGE=config["image"])
            sys.argv[1:] = config["runner"] + ["--", json.dumps(config["pod"])]
            parents = {}
            with ExitStack() as stack:
                if cluster.run(stack, parents):
                    sys.exit("Volume operation failed")
                for i, (claim, seeds) in enumerate(config["seeds"].items()):
                    view = Path(tmp) / f"images/vol-{i:06d}" if os.environ.get("K8S_IR_COW") else None
                    upper = (Path(tmp) / f"images/upper-{i}").resolve()
                    snapshot(upper, config["outputs"][claim], len(seeds), parents[claim], view)


if __name__ == "__main__":
    main()
