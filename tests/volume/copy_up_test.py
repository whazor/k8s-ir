"""Measure copy-up and replay deletions without requiring the OCI catalog."""
from contextlib import ExitStack
from pathlib import Path
import random
import tarfile
import tempfile
import time

from volume import BLOCK, DELTA, mount_claims, restore, snapshot, unpack


def mount_pair(stack, store, parent, child):
    store.mkdir()
    (store / "catalog.json").write_text("{}")
    restore(stack, store, {"default/branch": child, "default/parent": [parent]})
    assert len(list(store.glob("lower-*"))) == len(child)
    return store / "vol-000000", store / "vol-000001"


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    base = root / "base"
    base.mkdir()
    with (base / "large").open("wb") as stream:
        stream.truncate(256 * 1024 * 1024)
    (base / "small").write_bytes(b"a" * 4096)
    (base / "obsolete").touch()
    (base / "dir").mkdir()
    (base / "dir/old").touch()
    seed, delta = root / "seed.tar.gz", root / "delta.tar.gz"
    snapshot(base, seed, 0)
    store = root / "first"
    with ExitStack() as stack:
        branch, parent = mount_pair(stack, store, seed, [seed])
        assert (branch / "large").stat().st_size == 256 * 1024 * 1024
        with (branch / "small").open("r+b") as stream:
            stream.write(b"b")
        (branch / "obsolete").unlink()
        (branch / "dir/old").unlink()
        (branch / "dir").rmdir()
        (branch / "dir").mkdir()
        (branch / "dir/new").touch()
        assert (parent / "small").read_bytes() == b"a" * 4096
        assert (parent / "obsolete").exists()
        assert not (store / "upper-0/large").exists()
        assert (store / "upper-0/small").stat().st_size == 4096
        assert not list((store / "upper-1").iterdir())
    snapshot(store / "upper-0", delta, 1)
    with ExitStack() as stack:
        branch, parent = mount_pair(stack, root / "second", seed, [delta, seed])
        assert (branch / "small").read_bytes() == b"b" + b"a" * 4095
        assert not (branch / "obsolete").exists()
        assert [p.name for p in (branch / "dir").iterdir()] == ["new"]
        assert (parent / "dir/old").exists()
        # Even a one-byte modification copies the entire file on ext4.
        with (branch / "large").open("r+b") as stream:
            stream.write(b"X")
        assert (root / "second/upper-0/large").stat().st_size == 256 * 1024 * 1024
        with (parent / "large").open("rb") as stream:
            assert stream.read(1) == b"\0"


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    base = root / "base"
    base.mkdir()
    original = random.Random(42).randbytes(8 << 20)
    (base / "relation").write_bytes(original)
    seed, child, grandchild = [root / name for name in ("seed", "child", "grandchild")]
    snapshot(base, seed, 0)
    store = root / "edit"
    store.mkdir()
    parents = {}
    with ExitStack() as stack:
        paths = mount_claims(stack, store, {"db": [seed], "other": [seed]}, volume_parents=parents)
        with (Path(paths["db"]) / "relation").open("r+b") as stream:
            stream.seek(BLOCK + 10)
            stream.write(bytes([original[BLOCK + 10] ^ 1]))
        assert (Path(paths["other"]) / "relation").read_bytes() == original
        edited = (Path(paths["db"]) / "relation").read_bytes()

    start = time.monotonic()
    snapshot(store / "upper-0", root / "full", 1)
    middle = time.monotonic()
    snapshot(store / "upper-0", child, 1, parents["db"])
    print(f"8 MiB one-byte update: full={(middle-start)*1000:.1f} ms, blocks={(time.monotonic()-middle)*1000:.1f} ms")
    assert child.stat().st_size < 2 * BLOCK
    with tarfile.open(child) as archive:
        record = archive.getmember("./relation")
        assert DELTA in record.pax_headers and record.size == BLOCK + 8
    for case in ("missing", "corrupt"):
        wrong = root / case
        wrong.mkdir()
        if case == "corrupt":
            (wrong / "relation").write_bytes(b"x" * len(original))
        try:
            unpack(child, root / (case + "-out"), [wrong])
        except ValueError as exc:
            assert ("content mismatch" if case == "corrupt" else "invalid volume base") in str(exc)
        else:
            raise AssertionError("accepted a delta with an invalid base")

    store = root / "resize"
    store.mkdir()
    with ExitStack() as stack:
        paths = mount_claims(stack, store, {"db": [child, seed]}, volume_parents=parents)
        relation = Path(paths["db"]) / "relation"
        assert relation.read_bytes() == edited
        with relation.open("r+b") as stream:
            stream.truncate(3 * BLOCK + 13)
        relation.chmod(0o640)
    snapshot(store / "upper-0", grandchild, 2, parents["db"])
    with tarfile.open(grandchild) as archive:
        assert archive.getmember("./relation").size == 0

    for attempt in ("cold", "warm"):
        store = root / attempt
        store.mkdir()
        with ExitStack() as stack:
            paths = mount_claims(stack, store, {"db": [grandchild, seed, child], "sibling": [seed, child]},
                                 root / "cache", volume_parents=parents)
            relation = Path(paths["db"]) / "relation"
            assert relation.read_bytes() == edited[:3 * BLOCK + 13]
            assert relation.stat().st_mode & 0o777 == 0o640
            with relation.open("ab") as stream:
                stream.write(b"more")
            assert (Path(paths["sibling"]) / "relation").read_bytes() == edited
    snapshot(store / "upper-0", root / "append", 3, parents["db"])
    unpack(root / "append", root / "restored", parents["db"])
    assert (root / "restored/relation").read_bytes() == edited[:3 * BLOCK + 13] + b"more"
