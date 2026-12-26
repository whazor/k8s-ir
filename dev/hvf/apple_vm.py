"""Build a trusted local Linux template with up to four virtual CPUs on Apple Silicon."""

import lzma
import os
import plistlib
import select
import shutil
import socket
import subprocess
import time
from collections.abc import Iterator
from contextlib import ExitStack, contextmanager
from pathlib import Path

HERE = Path(__file__).resolve().parent


def tool(variable: str, pattern: str) -> Path:
    if variable in os.environ:
        return Path(os.environ[variable])
    results = sorted(Path("/nix/store").glob(pattern))
    if not results:
        raise FileNotFoundError(f"Set {variable} for {pattern}")
    return results[-1]


def build(work: Path) -> None:
    subprocess.run(
        [
            "/usr/bin/clang",
            "-O2",
            "-Wall",
            "-mmacosx-version-min=15.0",
            "-framework",
            "Hypervisor",
            HERE / "host.c",
            "-o",
            work / "host",
        ],
        check=True,
    )
    (work / "rights.plist").write_bytes(
        plistlib.dumps({"com.apple.security.hypervisor": True})
    )
    subprocess.run(
        [
            "/usr/bin/codesign",
            "--force",
            "--sign",
            "-",
            "--entitlements",
            work / "rights.plist",
            work / "host",
        ],
        check=True,
    )


def boot_files(work: Path, files: dict[str, Path] | None = None) -> None:
    busy = tool(
        "BRANCH_BUSYBOX",
        "*-busybox-static-aarch64-unknown-linux-musl-1.37.0/bin/busybox",
    )
    kernel = tool("BRANCH_LINUX", "*-linux-6.1.143")
    dtc = tool("BRANCH_DTC", "*-dtc-1.8.1/bin/dtc")
    if not (work / "Image").exists():
        (work / "Image").symlink_to(kernel / "Image")
    buf = bytearray()

    def entry(
        path: str, mode: int, contents: bytes = b"", major: int = 0, minor: int = 0
    ) -> None:
        name = path.encode() + b"\0"
        buf.extend(
            b"070701"
            + b"".join(
                b"%08x" % i
                for i in [
                    len(buf) + 1,
                    mode,
                    0,
                    0,
                    1,
                    0,
                    len(contents),
                    0,
                    1,
                    major,
                    minor,
                    len(name),
                    0,
                ]
            )
        )
        buf.extend(name)
        buf.extend(b"\0" * (-len(buf) % 4))
        buf.extend(contents)
        buf.extend(b"\0" * (-len(buf) % 4))

    # The kernel reads a newc archive. Keep the payload separate from the
    # reusable base so each new seed can load different fixture inputs.
    for name in ("bin", "dev", "proc", "sys", "root", "payload"):
        entry(name, 0o40755)
    entry("dev/console", 0o20600, b"", 5, 1)
    entry("bin/busybox", 0o100755, busy.read_bytes())
    entry("init", 0o100755, (HERE / "init").read_bytes())
    if files is None:
        entry("pack", 0o100644)
    else:
        for name in ("llc", "stp", "bridge", "veth", "overlay"):
            path = next((kernel / "lib/modules").glob(f"*/kernel/**/{name}.ko.xz"))
            entry(f"{name}.ko", 0o100644, lzma.decompress(path.read_bytes()))
        for name, path in {**files, "guest.py": HERE / "guest.py"}.items():
            if not name or name in (".", "..") or name != Path(name).name:
                raise ValueError(name)
            entry("payload/" + name, 0o100644, path.read_bytes())
    entry("TRAILER!!!", 0)
    (work / "initrd").write_bytes(buf)
    tree = (
        (HERE / "board.dts")
        .read_text()
        .replace("INITRDEND", hex(0x4C000000 + len(buf)))
        .replace("chosen {", "chosen { rng-seed = [" + os.urandom(64).hex(" ") + "];")
    )
    subprocess.run(
        [dtc, "-O", "dtb", "-o", work / "dtb"], input=tree, text=True, check=True
    )


def pack(work: Path, archive: Path) -> None:
    boot_files(work)
    # Linux extracts the tar to preserve ownership, case-sensitive paths and links.
    base = work / "base"
    if base.exists():
        raise FileExistsError(base)
    subprocess.run(
        ["mke2fs", "-q", "-F", "-t", "ext4", "-b", "4096", base, "4G"], check=True
    )
    with base.open("ab") as out, archive.open("rb") as src:
        shutil.copyfileobj(src, out, 1024 * 1024)
    subprocess.run(["./host", "pack"], cwd=work, check=True, timeout=125)
    with base.open("rb+") as f:
        f.truncate(4 << 30)


def seed(work: Path, files: dict[str, Path]) -> None:
    """Boot an APFS clone of the fixture disk and save the first ready state."""
    boot_files(work, files)
    if (work / "disk").exists() or (work / "ram").exists():
        raise FileExistsError("Use a new private work directory for each template")
    subprocess.run(["/bin/cp", "-c", "base", "disk"], cwd=work, check=True)
    subprocess.run(["./host", "seed"], cwd=work, timeout=300, check=True)
    if not (work / "state").is_file():
        raise RuntimeError("Missing VM state")


@contextmanager
def branches(work: Path, count: int, *, cpus: int = 1) -> Iterator[list[int]]:
    """Start all guests before waiting for readiness. Close every child on failure."""
    if not 1 <= cpus <= 4:
        raise ValueError("Expected one to four virtual CPUs per guest")
    if count < 1:
        raise ValueError("Expected at least one branch")
    guests = []
    ports = []

    def release(vm: subprocess.Popen[bytes]) -> None:
        if vm.poll() is None:
            vm.terminate()
        try:
            vm.wait(timeout=3)
        except subprocess.TimeoutExpired:
            vm.kill()
            vm.wait()
        if vm.stdout:
            vm.stdout.close()

    with ExitStack() as cleanup:
        for _ in range(count):
            with socket.create_server(("127.0.0.1", 0)) as listener:
                ports.append(listener.getsockname()[1])
                listener.setblocking(False)
                fd = listener.fileno()
                proc = subprocess.Popen(
                    ["./host", "restore", str(fd), *([str(cpus)] if cpus > 1 else [])],
                    cwd=work,
                    pass_fds=(fd,),
                    stdout=subprocess.PIPE,
                    bufsize=0,
                )
                cleanup.callback(release, proc)
                guests.append(proc)
        end = time.monotonic() + 15
        for vm in guests:
            assert vm.stdout
            while select.select([vm.stdout], [], [], max(0, end - time.monotonic()))[0]:
                line = vm.stdout.readline()
                if not line:
                    raise RuntimeError(f"VM exited before restore: {vm.wait()}")
                if line.startswith(b"branch ready "):
                    break
                print(line.decode(errors="replace"), end="", flush=True)
            else:
                raise TimeoutError("Guest did not resume")
        yield ports
        for vm in guests:
            if vm.poll() is not None:
                raise RuntimeError(f"VM exited: {vm.returncode}")
