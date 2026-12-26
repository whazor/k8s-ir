"""Package a trusted Linux Bazel executable as a local Pod image."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys

from prepare import write_catalog


def build(store, ref, ldd, binary, assets):
    executable = "/bin/" + binary.name
    files = {dest: Path(path) for dest, path in assets.items()}
    if executable in files:
        raise ValueError(f"asset would overwrite {executable}")
    files[executable] = binary

    # Preserve the loader path, even when it is a symlink on the host.
    result = subprocess.run([ldd, binary], text=True, capture_output=True)
    output = result.stdout + result.stderr
    if "not found" in output or "Error loading" in output:
        raise ValueError(output)
    if result.returncode and "not a dynamic executable" not in output and "Not a valid dynamic program" not in output:
        raise ValueError(output)
    for line in result.stdout.splitlines():
        for word in line.split():
            if word.startswith("/") and Path(word).is_file():
                files[word] = Path(word)

    digest = hashlib.sha256()
    for dest, path in sorted(files.items()):
        digest.update(dest.encode() + b"\0" + hashlib.sha256(path.read_bytes()).digest())
    key = digest.hexdigest()
    write_catalog(store, {ref: (key, {"Entrypoint": [executable]})}, snapshot=True)
    for dest, path in files.items():
        target = store / key / dest.lstrip("/")
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(path, target)


if __name__ == "__main__":
    build(Path(sys.argv[1]).absolute(), sys.argv[2], sys.argv[3], Path(sys.argv[4]), json.loads(sys.argv[5]))
