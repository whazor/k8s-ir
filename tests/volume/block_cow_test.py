"""Compare live allocation, then exercise the IR filesystem and portable replay."""
from contextlib import ExitStack
import os
from pathlib import Path
import random
import sys
import tempfile
import time

from volume import BLOCK, mount_claims, snapshot

helper = sys.argv[1]


def helpers():
    children = Path("/proc/thread-self/children").read_text().split()
    return [pid for pid in children if os.path.samefile(f"/proc/{pid}/exe", helper)]


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    base = root / "base"
    base.mkdir()
    original = random.Random(42).randbytes(5 * BLOCK + 17)
    (base / "data").write_bytes(original)
    (base / "deleted").write_text("gone")
    (base / "reset").write_bytes(original)
    with (base / "large").open("wb") as stream:
        stream.write(original)
        stream.truncate(256 << 20)
    seed = root / "seed"
    snapshot(base, seed, 0)
    cache = root / "cache"

    for backend, cow in [("overlay", None), ("fuse", helper)]:
        store = root / backend
        store.mkdir()
        with ExitStack() as stack:
            claims = mount_claims(stack, store, {"a": [seed], "b": [seed]}, cache, cow=cow)
            a, b = Path(claims["a"]), Path(claims["b"])
            assert len(helpers()) == (1 if cow else 0)
            start = time.monotonic()
            with (a / "large").open("r+b", buffering=0) as f:
                f.seek(9)
                f.write(b"!")
                os.fsync(f.fileno())
            elapsed = (time.monotonic() - start) * 1000
            allocated = (store / "upper-0/large").stat().st_blocks * 512
            print(f"{backend} 256 MiB first write + fsync: {elapsed:.2f} ms, {allocated} bytes allocated")
            if cow:
                # Allow space for the xattr on filesystems with external metadata.
                assert BLOCK <= allocated <= 4 * BLOCK, allocated
            with (a / "large").open("rb") as f, (b / "large").open("rb") as other:
                assert f.read(len(original)) == original[:9] + b"!" + original[10:]
                assert other.read(len(original)) == original
        assert not os.path.ismount(a) and not os.path.ismount(b)
        assert not helpers()

    # All claims inherit exactly the same files. Writes, truncation and
    # renames must stay local even when the original path is identical.
    store = root / "many"
    store.mkdir()
    seeds = {f"ns/claim-{i}": [seed] for i in range(12)}
    with ExitStack() as stack:
        paths = mount_claims(stack, store, seeds, cache, cow=helper)
        assert len(paths) == len(seeds)
        assert len(helpers()) == 1
        assert {os.stat(path).st_dev for path in paths.values()} == {(store / "cow").stat().st_dev}
        for i, path in enumerate(paths.values()):
            data = Path(path) / "data"
            with data.open("r+b", buffering=0) as writer:
                writer.truncate(BLOCK + i)
                os.pwrite(writer.fileno(), bytes([i]), 3)
            data.rename(Path(path) / "renamed")
        for i, path in enumerate(paths.values()):
            expected = original[:3] + bytes([i]) + original[4:BLOCK+i]
            assert (Path(path) / "renamed").read_bytes() == expected
        assert len(helpers()) == 1
        print(f"{len(paths)} claims served by one FUSE helper")
    assert not helpers()
    assert not os.path.ismount(store / "cow")
    assert not any(os.path.ismount(p) for p in paths.values())
    assert not any(os.path.ismount(p) for p in (store / "backing").iterdir())

    store = root / "edit"
    store.mkdir()
    parents = {}
    delta = root / "delta"
    with ExitStack() as stack:
        paths = mount_claims(stack, store, {"db": [seed]}, cache, cow=helper, volume_parents=parents)
        db = Path(paths["db"])
        path = db / "data"
        with path.open("r+b", buffering=0) as writer, path.open("rb", buffering=0) as reader:
            # Partial first/last blocks surrounding a full zero overwrite.
            change = bytes(BLOCK + 10)
            os.pwrite(writer.fileno(), change, BLOCK - 5)
            expected = original[:BLOCK-5] + change + original[2*BLOCK+5:]
            assert reader.read() == expected
            writer.truncate(4 * BLOCK + 2)
            writer.truncate(len(original))
            expected = expected[:4*BLOCK+2].ljust(len(original), b"\0")
            path.rename(db / "renamed")
            assert os.pread(reader.fileno(), len(original), 0) == expected
        assert (db / "renamed").read_bytes() == expected
        path.write_text("replacement")
        (db / "reset").write_bytes(b"short")
        assert (db / "reset").read_bytes() == b"short"
        (db / "deleted").unlink()
        (db / "created").mkdir()
        (db / "created/file").write_text("new")
        with (db / "large").open("r+b", buffering=0) as f:
            os.pwrite(f.fileno(), b"X", 7)
        snapshot(store / "upper-0", delta, 1, parents["db"], db)
        assert delta.stat().st_size < 128 * 1024
    for backend, cow in [("replay", None), ("replay-cow", helper)]:
        store = root / backend
        store.mkdir()
        with ExitStack() as stack:
            paths = mount_claims(stack, store, {"db": [delta, seed]}, cache, cow=cow)
            db = Path(paths["db"])
            assert (db / "renamed").read_bytes() == expected
            assert (db / "reset").read_bytes() == b"short"
            assert (db / "data").read_bytes() == b"replacement"
            assert (db / "created/file").read_text() == "new"
            assert not (db / "deleted").exists()
            with (db / "large").open("rb") as f:
                assert f.read(len(original)) == original[:7] + b"X" + original[8:]
