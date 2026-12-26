"""Build an immutable Pod store from Bazel outputs in OCI layer order."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile

from prepare import cache_layer, unpack, write_catalog


def build(store, ref, config, layers):
    raw = config.read_bytes()
    document = json.loads(raw)
    arch = {"aarch64": "arm64", "x86_64": "amd64"}[os.uname().machine]
    if (document["os"], document["architecture"]) != ("linux", arch):
        raise ValueError(f"expected linux/{arch} image for {ref}")

    # Use uncompressed hashes so recompressing a layer leaves its identity intact.
    expected = document.get("rootfs", {}).get("diff_ids")
    if expected is not None and len(expected) != len(layers):
        raise ValueError(f"layer count does not match the config for {ref}")
    digest = hashlib.sha256(hashlib.sha256(raw).digest())
    store.mkdir(parents=True, exist_ok=True)
    # Keep temporary layers on the output filesystem so unpack can hardlink files.
    with tempfile.TemporaryDirectory(dir=store) as tmp:
        archives = []
        for index, blob in enumerate(layers):
            archive = Path(tmp) / str(index)
            actual = cache_layer(blob, archive, expected[index] if expected is not None else None)
            digest.update(actual)
            archives.append(archive)
        key = digest.hexdigest()
        root = store / key
        root.mkdir(parents=True)
        unpack(root, archives)
        write_catalog(store, {ref: (key, document.get("config") or {})}, snapshot=True)


if __name__ == "__main__":
    build(Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3]), list(map(Path, sys.argv[4:])))
