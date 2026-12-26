"""Build a reproducible native package and flat APT repository. Signing is separate."""
import gzip
from hashlib import sha256
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

out, dpkg, arch, version, *inputs = sys.argv[1:]
repo = Path(out)
if not re.fullmatch(r"[0-9][0-9a-zA-Z.+~]*", version):
    raise ValueError(f"Invalid DEB_VERSION {version!r}")
package = repo / f"k8s-ir_{version}_{arch}.deb"
control = f"""Package: k8s-ir
Version: {version}
Architecture: {arch}
Section: devel
Priority: optional
Maintainer: k8s-ir maintainers <whazor@users.noreply.github.com>
Homepage: https://k8s-ir.nanne.dev/
Depends: libc6 (>= 2.38), libbpf1, libevent-2.1-7t64, libevent-openssl-2.1-7t64, libjansson4, libssl3t64, crun, iproute2, python3 (>= 3.12), ca-certificates
Description: Disposable single-node Kubernetes server for local testing and CI
"""

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    (root / "DEBIAN").mkdir()
    (root / "DEBIAN/control").write_text(control)
    for src in map(Path, inputs):
        executable = src.name in ("k8s-ir", "k8s-ir-prepare")
        if executable:
            dst = root / "usr/bin" / src.name
        elif src.name in ("prepare.py", "images.json"):
            dst = root / "usr/lib/k8s-ir" / src.name
        else:
            dst = root / "usr/share/doc/k8s-ir" / ("copyright" if src.name == "LICENSE" else src.name)
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dst)
        dst.chmod(0o755 if executable else 0o644)
    root.chmod(0o755)
    subprocess.run([dpkg, "--build", "--root-owner-group", "-Zgzip", tmp, package], check=True)

index = (control + f"Filename: {package.name}\nSize: {package.stat().st_size}\n"
         f"SHA256: {sha256(package.read_bytes()).hexdigest()}\n\n").encode()
(repo / "Packages").write_bytes(index)
(repo / "Packages.gz").write_bytes(gzip.compress(index, mtime=0))
release = f"Origin: k8s-ir\nLabel: k8s-ir\nArchitectures: {arch}\nSHA256:\n"
for name in ("Packages", "Packages.gz"):
    data = (repo / name).read_bytes()
    release += f" {sha256(data).hexdigest()} {len(data)} {name}\n"
(repo / "Release").write_text(release)
