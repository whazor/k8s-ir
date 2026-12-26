"""Start isolated k8s-ir branches in a disposable Linux guest."""

import ctypes
import fcntl
import os
import select
import socket
import subprocess
import sys
import tempfile
import time
from collections.abc import Iterator
from contextlib import ExitStack, contextmanager
from pathlib import Path

CGROUP = Path("/sys/fs/cgroup")


def inside(command: list[str]) -> None:
    # Bazel created the owning user namespace. A second unshare(CLONE_NEWUSER)
    # here would put the workload in a different namespace from its token.
    if (
        os.getuid() != 0
        or os.readlink("/proc/self/ns/user") == os.environ["OUTER_USER_NS"]
    ):
        raise RuntimeError("Expected Bazel's private user namespace")
    if os.readlink("/proc/self/ns/net") == os.environ["OUTER_NET_NS"] or os.listdir(
        "/sys/class/net"
    ) != ["lo"]:
        raise RuntimeError("Expected private loopback")
    os.unshare(os.CLONE_NEWCGROUP)
    subprocess.run(
        [
            "/bin/busybox",
            "mount",
            "-t",
            "cgroup2",
            "-o",
            "nosuid,nodev,noexec",
            "none",
            CGROUP,
        ],
        check=True,
    )
    if (
        Path("/proc/self/cgroup").read_text().strip() != "0::/"
        or not (CGROUP / "pods").is_dir()
    ):
        raise RuntimeError("Expected private control group")

    libc = ctypes.CDLL(None, use_errno=True)
    context = libc.syscall(430, b"bpf", 1)  # fsopen, FSOPEN_CLOEXEC
    if context < 0:
        raise OSError(ctypes.get_errno(), "fsopen")
    # linux-sandbox closes all extra descriptors. Use its standard input only
    # for the private handshake, then disconnect it before the workload starts.
    with socket.socket(fileno=os.dup(0)) as channel:
        namespace = os.open("/proc/self/ns/user", os.O_RDONLY)
        socket.send_fds(channel, [b"F"], [context, namespace])
        os.close(namespace)
        if channel.recv(1) != b"D":
            raise RuntimeError("BPF delegation failed")
    mount = libc.syscall(432, context, 1, 0)  # fsmount, FSMOUNT_CLOEXEC
    if mount < 0:
        raise OSError(ctypes.get_errno(), "fsmount")
    os.close(context)
    ms_bind = 4096
    if libc.mount(
        os.fsencode(f"/proc/self/fd/{mount}"), b"/sys/fs/bpf", None, ms_bind, None
    ):
        raise OSError(ctypes.get_errno(), "bind delegated BPF filesystem")
    os.close(mount)
    with open(os.devnull, "rb") as null:
        os.dup2(null.fileno(), 0)
    os.environ.update(
        K8S_IR_NETWORK="ebpf",
        K8S_IR_CGROUP=str(CGROUP / "pods"),
        LIBBPF_BPF_TOKEN_PATH="/sys/fs/bpf",
    )
    os.execv(command[0], command)


@contextmanager
def sandbox(
    role: str, command: list[str]
) -> Iterator[tuple[int, subprocess.Popen[bytes]]]:
    """The guest launcher owns all paths and starts only the trusted bootstrap."""
    uid = {"local": 1000, "test": 1001}[role]
    with ExitStack() as stack:
        work = Path(
            stack.enter_context(
                tempfile.TemporaryDirectory(prefix=f"ir-{role}-", dir="/tmp")
            )
        )
        os.chown(work, uid, uid)
        group = CGROUP / work.name
        pods = group / "pods"
        for path in (group, pods):
            path.mkdir()
            stack.callback(path.rmdir)
            # Migration requires permission in the target and the common ancestor.
            os.chown(path / "cgroup.procs", uid, uid)

        host, child = socket.socketpair()
        stack.enter_context(host)
        stack.enter_context(child)
        env = {
            "PATH": "/bin:/usr/bin:/sbin",
            "LD_LIBRARY_PATH": "/lib/cxx",
            "HOME": str(work),
            "TMPDIR": str(work),
            "TEST_TMPDIR": str(work),
            "OUTER_USER_NS": os.readlink("/proc/self/ns/user"),
            "OUTER_NET_NS": os.readlink("/proc/self/ns/net"),
        }
        # The single-threaded guest launcher places the sandbox in its subtree
        # before dropping credentials. The Pods start in an empty child group.
        logs = stack.enter_context(tempfile.TemporaryFile())
        (group / "cgroup.procs").write_text("0")
        try:
            process = subprocess.Popen(
                [
                    "/linux-sandbox",
                    "-N",
                    "-R",
                    "-W",
                    work,
                    "--",
                    sys.executable,
                    "-IBS",
                    __file__,
                    "inside",
                    *command,
                ],
                stdin=child,
                stdout=subprocess.PIPE,
                stderr=logs,
                user=uid,
                group=uid,
                extra_groups=[],
                env=env,
            )
        finally:
            (CGROUP / "cgroup.procs").write_text("0")
        child.close()
        with process:
            try:
                host.settimeout(5)
                msg, fds, flags, _ = socket.recv_fds(
                    host, 1, 2, socket.MSG_CMSG_CLOEXEC
                )
                if msg != b"F" or len(fds) != 2 or flags & socket.MSG_CTRUNC:
                    for fd in fds:
                        os.close(fd)
                    raise RuntimeError("Missing sandbox filesystem or user namespace")
                context, namespace = fds
                stack.callback(os.close, namespace)
                try:
                    if os.path.samefile(namespace, "/proc/self/ns/user"):
                        raise RuntimeError(
                            "Sandbox shares the launcher's user namespace"
                        )
                    subprocess.run(
                        ["/bpf-token", "delegate"], stdin=context, check=True
                    )
                finally:
                    os.close(context)
                host.sendall(b"D")
                host.close()
                yield namespace, process
            except Exception:
                logs.seek(max(0, logs.tell() - 4096))
                for line in logs.read().splitlines():
                    print(f"{role}: {line!r}", file=sys.stderr)
                raise
            finally:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=3)
                    except subprocess.TimeoutExpired:
                        process.kill()


def namespace_id(fd: int) -> int:
    # nsfs inode numbers can be recycled immediately after the last close.
    ns_get_id = 0x8008B70D  # _IOR(NSIO, 13, __u64)
    return int.from_bytes(fcntl.ioctl(fd, ns_get_id, bytes(8)), sys.byteorder)


def serve() -> None:
    # Only the trusted guest image selects executables. No paths or arguments
    # from the worker protocol reach privileged operations.
    if Path("/proc/self/cgroup").read_text().strip() != "0::/":
        raise RuntimeError("Start from the disposable guest's root control group")
    with sandbox("local", ["/server"]) as (local_ns, server):
        assert server.stdout
        ready, _, _ = select.select([server.stdout], [], [], 5)
        if not ready or not server.stdout.readline(128).startswith(
            b"http://127.0.0.1:"
        ):
            raise RuntimeError("Local k8s-ir did not start")
        local = namespace_id(local_ns)
        previous = None
        print(f"IR ready {local}", flush=True)
        for line in sys.stdin:
            if line == "reset\n":
                break
            if line != "branch\n":
                raise ValueError("Unexpected branch command")
            command = [
                sys.executable,
                "-BS",
                "/check.py",
                "/server",
                "/bin/busybox",
                "ebpf",
            ]
            start = time.monotonic()
            with sandbox("test", command) as (test_ns, test):
                identity = namespace_id(test_ns)
                if identity in (local, previous):
                    raise RuntimeError("Expected a fresh test user namespace")
                previous = identity
                output, _ = test.communicate(timeout=30)
                if test.returncode:
                    raise RuntimeError(
                        f"Network check failed with {test.returncode}: {output[-1024:]!r}"
                    )
            if server.poll() is not None:
                raise RuntimeError("Local k8s-ir stopped during the test")
            elapsed = (time.monotonic() - start) * 1000
            print(
                f"network branch {identity} including teardown: {elapsed:.1f} ms",
                file=sys.stderr,
            )
            print(f"IR result {identity} {test.returncode}", flush=True)
    print("IR released", flush=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["inside"]:
        inside(sys.argv[2:])
    elif sys.argv[1:] == ["serve"]:
        serve()
    else:
        raise SystemExit("Use the disposable Linux guest entry point")
