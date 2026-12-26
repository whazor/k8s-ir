"""Check token delegation in an offline test VM. Run only on a disposable guest."""

import ctypes
import errno
import os
import socket
import subprocess
import sys
from pathlib import Path

HELPER = "/bpf-token"
OBJECT = "/connect4.bpf.o"
GROUP = "/sys/fs/cgroup/check"
libc = ctypes.CDLL(None, use_errno=True)
bpf = ctypes.CDLL("/libbpf.so.1", use_errno=True)
BPF_F_TOKEN_FD = 1 << 16
HASH, ARRAY, PERCPU_ARRAY, LRU_HASH = 1, 2, 6, 9


class MapOptions(ctypes.Structure):
    """libbpf bpf_map_create_opts through token_fd."""

    _fields_ = [
        ("sz", ctypes.c_size_t),
        ("btf_fd", ctypes.c_uint32),
        ("btf_key_type_id", ctypes.c_uint32),
        ("btf_value_type_id", ctypes.c_uint32),
        ("btf_vmlinux_value_type_id", ctypes.c_uint32),
        ("inner_map_fd", ctypes.c_uint32),
        ("map_flags", ctypes.c_uint32),
        ("map_extra", ctypes.c_uint64),
        ("numa_node", ctypes.c_uint32),
        ("map_ifindex", ctypes.c_uint32),
        ("value_type_btf_obj_fd", ctypes.c_int32),
        ("token_fd", ctypes.c_uint32),
    ]


def check_map(token: int, kind: int, *, allowed: bool) -> None:
    opts = MapOptions(
        sz=ctypes.sizeof(MapOptions), map_flags=BPF_F_TOKEN_FD, token_fd=token
    )
    fd = bpf.bpf_map_create(kind, None, 4, 4, 1, ctypes.byref(opts))
    if fd < 0:
        if not allowed and ctypes.get_errno() in (errno.EPERM, errno.EACCES):
            return
        raise OSError(ctypes.get_errno(), f"create map type {kind}")
    os.close(fd)
    if not allowed:
        raise RuntimeError(f"Unexpected permission for map type {kind}")


def check_hooks() -> None:
    bpf.bpf_object__open_file.restype = ctypes.c_void_p
    bpf.bpf_object__find_program_by_name.restype = ctypes.c_void_p
    bpf.bpf_program__attach_cgroup.restype = ctypes.c_void_p
    obj = ctypes.c_void_p(bpf.bpf_object__open_file(os.fsencode(OBJECT), None))
    if not obj.value or bpf.bpf_object__load(obj):
        raise OSError(ctypes.get_errno(), "load k8s-ir object")
    # Keep every link open until this short-lived child exits.
    group = os.open(GROUP, os.O_DIRECTORY | os.O_RDONLY)
    link_ids = set()
    for name in (
        b"connect4",
        b"send4",
        b"connect6",
        b"send6",
        b"recv4",
        b"recv6",
        b"protocols",
    ):
        program = ctypes.c_void_p(bpf.bpf_object__find_program_by_name(obj, name))
        if not program.value:
            raise RuntimeError(f"Missing program {name!r}")
        link = ctypes.c_void_p(bpf.bpf_program__attach_cgroup(program, group))
        if not link.value:
            raise OSError(ctypes.get_errno(), f"attach {name!r}")
        fd = bpf.bpf_link__fd(link)
        info = Path(f"/proc/self/fdinfo/{fd}").read_text()
        link_ids.update(
            line for line in info.splitlines() if line.startswith("link_id:")
        )
    if len(link_ids) != 7:
        raise RuntimeError(f"Expected seven distinct links, got {link_ids}")
    print("Attached all seven k8s-ir hooks in the disposable guest")


def enter_namespace() -> None:
    os.unshare(os.CLONE_NEWUSER | os.CLONE_NEWNS)
    Path("/proc/self/setgroups").write_text("deny")
    Path("/proc/self/uid_map").write_text("0 1000 1")
    Path("/proc/self/gid_map").write_text("0 1000 1")


def owner(channel: socket.socket) -> None:
    enter_namespace()
    context = libc.syscall(430, b"bpf", 1)  # fsopen, FSOPEN_CLOEXEC
    if context < 0:
        raise OSError(ctypes.get_errno(), "fsopen")
    attempt = subprocess.run(
        [HELPER, "delegate"], stdin=context, stderr=subprocess.PIPE
    )
    if not attempt.returncode or b"PermissionDenied" not in attempt.stderr:
        raise RuntimeError(f"Expected denial of self-delegation, got {attempt!r}")
    socket.send_fds(channel, [b"F"], [context])
    if channel.recv(1) != b"D":
        raise RuntimeError("Delegation failed")
    mount = libc.syscall(432, context, 1, 0)  # fsmount, FSMOUNT_CLOEXEC
    if mount < 0:
        raise OSError(ctypes.get_errno(), "fsmount")
    # fsmount returns an O_PATH descriptor. Token creation needs a readable root.
    path = f"/proc/self/fd/{mount}"
    root = os.open(path, os.O_RDONLY | os.O_DIRECTORY)
    token = bpf.bpf_token_create(root, None)
    if token < 0:
        raise OSError(ctypes.get_errno(), "create BPF token")
    info = Path(f"/proc/self/fdinfo/{token}").read_text()
    policy = {}
    for line in info.splitlines():
        if line.startswith("allowed_"):
            key, value = line.split(":")
            policy[key] = int(value, 16)
    if policy != {
        "allowed_cmds": 0x10040021,
        "allowed_maps": 0x206,
        "allowed_progs": 0x40102,
        "allowed_attachs": 0x18CC03,
    }:
        raise RuntimeError(f"Unexpected token permissions {policy}")
    for kind in (HASH, ARRAY, LRU_HASH):
        check_map(token, kind, allowed=True)
    check_map(token, PERCPU_ARRAY, allowed=False)
    print("Owner passed the policy and map checks")
    namespace = os.open("/proc/self/ns/user", os.O_RDONLY)
    socket.send_fds(channel, [b"T"], [root, token, namespace])
    os.environ["LIBBPF_BPF_TOKEN_PATH"] = path
    check_hooks()


def sibling(root: int, token: int) -> None:
    enter_namespace()
    if bpf.bpf_token_create(root, None) >= 0 or ctypes.get_errno() != errno.EPERM:
        raise RuntimeError("Expected token creation to fail with EPERM in the sibling")
    check_map(token, LRU_HASH, allowed=False)
    print("Sibling could neither mint a token nor use the owner's token")


def join(namespace: int, token: int) -> None:
    os.setns(namespace, os.CLONE_NEWUSER)
    if not os.path.samefile(namespace, "/proc/self/ns/user"):
        raise RuntimeError("Joined the wrong user namespace")
    check_map(token, LRU_HASH, allowed=True)
    print("A second process used the token in the selected user namespace")


def start_child(role: str, *fds: int) -> subprocess.Popen[bytes]:
    return subprocess.Popen(
        [sys.executable, "-IBS", __file__, role, *map(str, fds)],
        pass_fds=fds,
        user=1000,
        group=1000,
        extra_groups=[],
    )


def check() -> None:
    host, guest = socket.socketpair()
    with guest, start_child("owner", guest.fileno()) as process, host:
        guest.close()
        msg, fds, _, _ = socket.recv_fds(host, 1, 1)
        if msg != b"F" or len(fds) != 1:
            raise RuntimeError("Missing filesystem context")
        try:
            subprocess.run([HELPER, "delegate"], stdin=fds[0], check=True)
        finally:
            os.close(fds[0])
        host.sendall(b"D")
        msg, fds, _, _ = socket.recv_fds(host, 1, 3)
        try:
            if msg != b"T" or len(fds) != 3:
                raise RuntimeError("Missing filesystem root, token or namespace")
            root, token, namespace = fds
            with start_child("sibling", root, token) as other:
                if other.wait(timeout=5):
                    raise RuntimeError("Sibling check failed")
            with start_child("join", namespace, token) as selected:
                if selected.wait(timeout=5):
                    raise RuntimeError("Namespace selection failed")
        finally:
            for fd in fds:
                os.close(fd)
        if process.wait(timeout=5):
            raise RuntimeError("Owner failed")


if __name__ == "__main__":
    if sys.argv[1:2] == ["sibling"]:
        sibling(int(sys.argv[2]), int(sys.argv[3]))
    elif sys.argv[1:2] == ["join"]:
        join(int(sys.argv[2]), int(sys.argv[3]))
    elif sys.argv[1:2] == ["owner"]:
        owner(socket.socket(fileno=int(sys.argv[2])))
    elif len(sys.argv) != 1:
        raise SystemExit("Run token_check.py without arguments")
    else:
        os.mkdir(GROUP)
        try:
            check()
        finally:
            os.rmdir(GROUP)
