"""Retarget the linked server before optimization and pack its ARM64 ELF closure."""
from postgres import postgres
import shutil
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

bitcode, manifest, llvm, clang, kubectl, snapshot, output = map(Path, sys.argv[1:])
tools = json.loads(manifest.read_text())
libs = [Path(p) / "lib" for p in tools["libraries"]]
loader = "ld-linux-aarch64.so.1"

# The generated bindings carry the build host's CPU attributes. Keep the
# 64-bit Linux C ABI and replace the architecture in the two embedded SQL blobs.
# Leave the launcher and networking as external symbols for workloads.c.
ir = subprocess.check_output([llvm / "llvm-extract", "--delete", "--func=launch",
                              "--func=c_O_DIRECTORY", "--func=c_O_NOFOLLOW",
                              "--func=network_start", "--func=network_sync",
                              bitcode, "-S", "-o", "-"], text=True)
ir = re.sub(r'^target .*$', '', ir, flags=re.M)
ir = re.sub(r'"target-cpu"="[^"]+"', '"target-cpu"="generic"', ir)
ir = re.sub(r'"(target-features|tune-cpu)"="[^"]+"', '', ir)
ir = re.sub(r'^@(schema|bootstrap) = .*$', lambda m: m[0].replace("amd64", "arm64").replace("crun://", "demo://"), ir, flags=re.M)

with tempfile.TemporaryDirectory() as tmp:
    obj = Path(tmp) / "server.o"
    server = Path(tmp) / "k8s-ir"
    source = Path(__file__).parent
    objects = {}
    for name in ("workloads", "market"):
        objects[name] = Path(tmp) / (name + ".o")
        subprocess.run([clang, "-target", "aarch64-linux-gnu", "-O2", "-Wall", "-Werror",
                        *["-I" + p + "/include" for p in tools["includes"]],
                        "-c", source / (name + ".c"), "-o", objects[name]], check=True)
    market = Path(tmp) / "market"
    subprocess.run([Path(tools["lld"]) / "bin/ld.lld", "-s", "-dynamic-linker", "/opt/k8s/" + loader,
                    libs[0] / "crt1.o", objects["market"], "-L" + tools["pq"] + "/lib",
                    *["-L" + str(p) for p in libs], "-levent", "-lpq", "-l:libc.so.6",
                    "-o", market], check=True)
    subprocess.run([clang, "-target", "aarch64-linux-gnu", "-O2", "-Wno-override-module",
                    "-x", "ir", "-", "-c", "-o", obj], input=ir, text=True, check=True)
    subprocess.run([Path(tools["lld"]) / "bin/ld.lld", "-s", "-dynamic-linker", "/opt/k8s/" + loader,
                    libs[0] / "crt1.o", obj, objects["workloads"], *["-L" + str(p) for p in libs],
                    "-levent_openssl", "-lssl", "-lcrypto", "-levent", "-lsqlite3",
                    "-ljansson", "-lbpf", "-l:libc.so.6", "-o", server], check=True)

    files = {"k8s-ir": server, loader: libs[0] / loader}
    pending = list(files.values())
    while pending:
        dynamic = subprocess.check_output([llvm / "llvm-readelf", "-d", pending.pop()], text=True)
        for name in re.findall(r'NEEDED.*?\[(.*?)\]', dynamic):
            if name not in files:
                files[name] = next(p / name for p in libs if (p / name).is_file())
                pending.append(files[name])

    postgres(tools, tmp, files, llvm)
    files["market"] = market
    files["market.html"] = source / "market.html"
    files["postgres.sh"] = source / "postgres.sh"
    files["postgres.tar"] = snapshot
    files["kubectl"] = kubectl
    root = Path(tmp) / "root"
    for name, path in sorted(files.items()):
        dest = root / name
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, dest)
        dest.chmod(0o755)
    subprocess.run([tools["squashfs"] + "/bin/mksquashfs", root, output,
                    "-noappend", "-all-root", "-all-time", "0", "-mkfs-time", "0",
                    "-processors", "2", "-no-progress", "-comp", "gzip"], check=True)
