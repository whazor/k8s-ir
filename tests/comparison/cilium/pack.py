"""Bundle pinned OCI manifests for K3s air-gap import without a registry daemon."""

import io
import json
import sys
import tarfile
from pathlib import Path

images = []
seen = set()
with tarfile.open(sys.argv[1], "w", dereference=True) as archive:

    def add(name, obj):
        body = json.dumps(obj).encode()
        info = tarfile.TarInfo(name)
        info.size = len(body)
        archive.addfile(info, io.BytesIO(body))

    add("oci-layout", {"imageLayoutVersion": "1.0.0"})
    for catalog in map(Path, sys.argv[2:]):
        folder = catalog.parent
        for ref, data in json.loads(catalog.read_text()).items():
            manifest = folder / "manifests" / data["digest"]
            images.append({
                "mediaType": json.loads(manifest.read_text())["mediaType"],
                "size": manifest.stat().st_size,
                "digest": "sha256:" + manifest.name,
                "platform": {"architecture": "amd64", "os": "linux"},
                "annotations": {"io.containerd.image.name": ref, "org.opencontainers.image.ref.name": ref.split(":")[-1]},
            })
            for blob in [manifest, folder / data["config"], *(folder / layer for layer in data["layers"])]:
                if blob.name not in seen:
                    info = tarfile.TarInfo("blobs/sha256/" + blob.name)
                    info.size = blob.stat().st_size
                    with blob.open("rb") as f:
                        archive.addfile(info, f)
                    seen.add(blob.name)
    add("index.json", {"schemaVersion": 2, "mediaType": "application/vnd.oci.image.index.v1+json", "manifests": images})
