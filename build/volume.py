"""Store OverlayFS changes as portable, ordered Bazel volume layers."""
import gzip
import json
import os
from pathlib import Path
import stat
import sys
import tarfile
import tempfile

import overlay

DEPTH = "k8s-ir.depth"
WHITEOUT = "k8s-ir.whiteout"
OPAQUE = "k8s-ir.opaque"


def snapshot(root, output, depth):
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
        return member.replace(deep=False, uid=0, gid=0, uname="", gname="", mtime=0, mode=member.mode & 0o777)

    with open(output, "wb") as raw, gzip.GzipFile("", "wb", 1, fileobj=raw, mtime=0) as stream:
        with tarfile.open(fileobj=stream, mode="w|", pax_headers={DEPTH: str(depth)}) as archive:
            archive.add(root, arcname=".", filter=encode)
    print(f"volume {Path(output).name}: cached={Path(output).stat().st_size} bytes")


def unpack(seed, root):
    root.mkdir(mode=0o700)
    markers = []

    def decode(member, dest):
        if not (member.isdir() or member.isreg()):
            raise ValueError(f"unsupported volume member: {member.name}")
        if Path(member.name).is_absolute() or ".." in Path(member.name).parts:
            raise ValueError(f"unsafe volume path: {member.name}")
        if WHITEOUT in member.pax_headers or OPAQUE in member.pax_headers:
            markers.append((root / member.name, member.isdir()))
        return tarfile.tar_filter(member.replace(deep=False, uid=None, gid=None, uname=None, gname=None), dest)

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


def restore(stack, store, seeds):
    overlay.isolate()
    catalog = store / "catalog.json"
    images = json.loads(catalog.read_text())
    sources, layers = {}, {}
    for index, (claim, archives) in enumerate(seeds.items()):
        # $(locations) in a test expands to space-separated runfile paths.
        if isinstance(archives, str):
            archives = archives.split()
        chain = []
        for seed in archives:
            if seed not in layers:
                layers[seed] = unpack(seed, store / f"lower-{len(layers)}")
            chain.append(layers[seed])
        chain.sort()
        if not chain or [d for d, _ in chain] != list(range(len(chain))):
            raise ValueError(f"missing or duplicate layers for {claim}")
        # Keep new_volume's fixed /vol-XXXXXX suffix for pinned subPaths.
        root = store / f"vol-{index:06d}"
        upper, work = store / f"upper-{index}", store / f"work-{index}"
        for path in (root, upper, work):
            path.mkdir(mode=0o700)
        overlay.mount(stack, store, [p for _, p in chain], upper, work, root)
        stack.callback(report, claim, root, upper)
        sources[claim] = str(root)
    images["@claims"] = sources
    catalog.write_text(json.dumps(images))
    shared = size(*(path for _, path in layers.values()))
    print(f"volume store: {len(layers)} layers ({shared}), {len(sources)} private mounts", flush=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        if sys.argv[1] == "empty":
            snapshot(Path(tmp), sys.argv[2], 0)
        else:
            import cluster
            config = json.loads(sys.argv[1])
            os.environ.update(TEST_TMPDIR=tmp, K8S_IR_VOLUMES=json.dumps(config["seeds"]),
                              K8S_IR_ONLY_IMAGE=config["image"])
            sys.argv[1:] = config["runner"] + ["--", json.dumps(config["pod"])]
            if cluster.main():
                sys.exit("Volume operation failed")
            for i, (claim, seeds) in enumerate(config["seeds"].items()):
                snapshot(Path(tmp) / f"images/upper-{i}", config["outputs"][claim], len(seeds))
