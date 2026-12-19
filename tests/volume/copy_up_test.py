"""Measure copy-up and replay deletions without requiring the OCI catalog."""
from contextlib import ExitStack
from pathlib import Path
import tempfile

from volume import restore, snapshot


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
