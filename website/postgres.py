"""Bundle the ARM64 PostgreSQL tools and their shared library dependencies."""
from pathlib import Path
import subprocess
import shutil
import re


def postgres(tools, tmp, files, llvm):
    pg = Path(tools["pg"])
    for name in ("initdb", "postgres", "psql", "pg_isready"):
        dest = Path(tmp) / name
        wrapped = pg / "bin" / ("." + name + "-wrapped")
        shutil.copyfile(wrapped if wrapped.exists() else pg / "bin" / name, dest)
        subprocess.run([tools["patchelf"] + "/bin/patchelf", "--set-interpreter",
                        "/opt/k8s/ld-linux-aarch64.so.1", dest], check=True)
        files["pg/bin/" + name] = dest
    share = pg / "share/postgresql"
    for path in share.rglob("*"):
        if path.is_file() and ("extension" not in path.parts or path.name.startswith("plpgsql")):
            files["pg/" + str(path.relative_to(pg))] = path
    for name in ["plpgsql.so", "dict_snowball.so"]:
        files["pg/lib/" + name] = pg / "lib" / name
    files["libpq.so.5"] = Path(tools["pq"]) / "lib/libpq.so.5"
    pending = [path for key, path in files.items() if key.startswith(("pg/bin/", "pg/lib/")) or key == "libpq.so.5"]
    while pending:
        path = pending.pop()
        dyn = subprocess.check_output([llvm / "llvm-readelf", "-d", path], text=True)
        paths = re.findall(r'(?:RUNPATH|RPATH).*?\[(.*?)\]', dyn)
        for name in re.findall(r'NEEDED.*?\[(.*?)\]', dyn):
            if name in files:
                continue
            candidates = [Path(p) / name for p in ":".join(paths).split(":")]
            lib = next((p for p in candidates if p.exists()), None)
            if not lib:
                raise ValueError(f"{path} needs {name} via {paths}")
            files[name] = lib
            pending.append(lib)
