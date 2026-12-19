"""Initialize a clean PostgreSQL data directory once per guest toolchain."""
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile


def guest_metadata(entry):
    entry.uid = entry.gid = 70
    entry.uname = entry.gname = "postgres"
    entry.mtime = 0
    return entry


manifest, output = map(Path, sys.argv[1:])
tools = json.loads(manifest.read_text())
with tempfile.TemporaryDirectory() as tmp:
    data = Path(tmp) / "db"
    subprocess.run([
        Path(tools["hostPg"]) / "bin/initdb", "-D", data, "--username=postgres",
        "--locale=C", "--encoding=UTF8", "--auth=trust", "--wal-segsize=1",
        "--no-sync", "-c", "dynamic_shared_memory_type=mmap",
        # GMT is built in. The guest has no host zoneinfo database.
        "-c", "timezone=GMT", "-c", "log_timezone=GMT",
    ], check=True)
    # SquashFS compresses the archive. Keep restoration a sequential read.
    with tarfile.open(output, "w", format=tarfile.USTAR_FORMAT) as archive:
        archive.add(data, arcname=".", filter=guest_metadata)
