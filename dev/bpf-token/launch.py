"""Run one trusted command in a delegated cgroup and token-owning user namespace."""
import ctypes
import os
from pathlib import Path
import socket
import subprocess
import sys

CGROUP = Path("/sys/fs/cgroup")
libc = ctypes.CDLL(None, use_errno=True)


def check(result, name):
    if result < 0:
        raise OSError(ctypes.get_errno(), name)
    return result


def delegate(channel, sudo, helper):
    # Stay in the original user namespace only long enough to authorize
    # the BPF filesystem. The privileged helper never runs the workload.
    with channel:
        message, fds, flags, _ = socket.recv_fds(channel, 1, 1, socket.MSG_CMSG_CLOEXEC)
        if not message:
            return  # The launcher failed before opening a filesystem.
        if message != b"F" or len(fds) != 1 or flags & socket.MSG_CTRUNC:
            raise RuntimeError("Missing BPF filesystem context")
        try:
            subprocess.run([sudo, "-n", helper, "delegate"], stdin=fds[0], check=True)
        finally:
            os.close(fds[0])


def launch(sudo, helper, command):
    uid, gid = os.getuid(), os.getgid()
    if not uid:
        raise RuntimeError("Run as the unprivileged owner of a delegated systemd service")
    outer, inner = socket.socketpair()
    pid = os.fork()
    if not pid:
        inner.close()
        delegate(outer, sudo, helper)
        os._exit(0)
    outer.close()
    with inner:
        os.unshare(os.CLONE_NEWUSER | os.CLONE_NEWNS)
        Path("/proc/self/setgroups").write_text("deny")
        Path("/proc/self/uid_map").write_text(f"0 {uid} 1")
        Path("/proc/self/gid_map").write_text(f"0 {gid} 1")
        check(libc.mount(None, b"/", None, (1 << 14) | (1 << 18), None), "private mounts")
        # Reuse the runner's cgroup2 mount options. A second cgroup2
        # mount can fail with EBUSY when the host uses nsdelegate.
        entry = next(line for line in Path("/proc/self/cgroup").read_text().splitlines()
                     if line.startswith("0::/"))
        group = CGROUP / entry.removeprefix("0::/")
        if group == CGROUP or ".." in group.parts:
            raise RuntimeError("Expected a delegated service cgroup")
        os.unshare(os.CLONE_NEWCGROUP)
        check(libc.mount(bytes(group), bytes(CGROUP), None, 4096, None), "bind delegated cgroup")
        if Path("/proc/self/cgroup").read_text().strip() != "0::/":
            raise RuntimeError("Expected cgroup v2 namespace root")
        pods = CGROUP / "pods"
        pods.mkdir()
        context = check(libc.syscall(430, b"bpf", 1), "fsopen(bpf)")
        socket.send_fds(inner, [b"F"], [context])
    if os.waitpid(pid, 0)[1]:
        raise RuntimeError("BPF delegation failed")
    mount = check(libc.syscall(432, context, 1, 0), "fsmount(bpf)")
    os.close(context)
    check(libc.mount(os.fsencode(f"/proc/self/fd/{mount}"), b"/sys/fs/bpf", None, 4096, None),
          "bind delegated BPF filesystem")
    os.close(mount)
    os.environ.update(K8S_IR_NETWORK="ebpf", K8S_IR_CGROUP=str(pods),
                      LIBBPF_BPF_TOKEN_PATH="/sys/fs/bpf")
    os.execvp(command[0], command)


if __name__ == "__main__":
    launch(sys.argv[1], sys.argv[2], sys.argv[3:])
