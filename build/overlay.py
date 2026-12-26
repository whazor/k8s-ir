"""Private, rootless Linux OverlayFS mounts for the cluster runner."""
import ctypes
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time

libc = ctypes.CDLL(None, use_errno=True)
MS_PRIVATE = 1 << 18
MS_REC = 1 << 14
MS_BIND = 1 << 12
MS_NOSUID = 2
MS_NODEV = 4


def check(rc):
    if rc:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def isolate():
    uid, gid = os.getuid(), os.getgid()
    # A delegated BPF filesystem belongs to this user namespace.
    if not os.environ.get("LIBBPF_BPF_TOKEN_PATH"):
        os.unshare(os.CLONE_NEWUSER)
        Path("/proc/self/uid_map").write_text(f"0 {uid} 1")
        Path("/proc/self/setgroups").write_text("deny")
        Path("/proc/self/gid_map").write_text(f"0 {gid} 1")
    os.unshare(os.CLONE_NEWNS)
    check(libc.mount(None, b"/", None, MS_REC | MS_PRIVATE, None))


def mount(stack, store, lower, upper, work, root):
    # Short relative paths avoid separator escaping and mount option limits.
    cwd = Path.cwd()
    try:
        os.chdir(store)
        layers = ":".join(path.name for path in reversed(lower))
        for path in (upper, work):
            if path.parent != store:
                (store / path.name).symlink_to(path)
        options = f"lowerdir={layers},upperdir={upper.name},workdir={work.name},userxattr"
        check(libc.mount(b"overlay", os.fsencode(root), b"overlay",
                         MS_NOSUID | MS_NODEV, os.fsencode(options)))
    finally:
        os.chdir(cwd)
    stack.callback(unmount, root)


def unmount(root):
    check(libc.umount(os.fsencode(root)))


def bind(stack, source, root):
    """Expose just one claim at the runtime's usual volume path."""
    check(libc.mount(os.fsencode(source), os.fsencode(root), None, MS_BIND, None))
    stack.callback(unmount, root)


def sparse_layer(source, dest):
    """Mirror metadata, including whiteouts, without copying seeded bytes."""
    def placeholder(src, dst):
        length = os.stat(src).st_size
        with open(dst, "xb") as file:
            file.truncate(length)
            if length:
                os.setxattr(file.fileno(), "user.k8s-ir.base", os.fsencode(src))
        shutil.copystat(src, dst)

    cached = source.is_symlink()
    source = source.resolve()
    # Cached layers get one shared mirror across all tests. The xattr
    # points at the final, immutable source, never a staging directory.
    target = source.parent / "sparse-v1" if cached else dest
    if not target.exists():
        with tempfile.TemporaryDirectory(dir=target.parent) as tmp:
            tree = Path(tmp) / "tree"
            shutil.copytree(source, tree, copy_function=placeholder)
            try:
                tree.rename(target)
            except OSError:
                if not target.is_dir():
                    raise
    if cached:
        dest.symlink_to(target)
    return dest


def mount_cow(stack, helper, backing, root):
    """Serve all claims from one IR process outside the Pod namespaces."""
    if not os.access("/dev/fuse", os.R_OK | os.W_OK):
        raise RuntimeError("block_cow requires access to /dev/fuse")
    proc = subprocess.Popen([helper, "-f", "-s", "-o", "default_permissions", root],
                            env=dict(os.environ, K8S_IR_COW_BACKING=str(backing)))

    def stop():
        try:
            if mounted or os.path.ismount(root):
                unmount(root)
            else:
                proc.terminate()
            status = proc.wait(timeout=5)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
        if status and mounted:
            raise RuntimeError(f"volume helper exited with status {status}")

    mounted = False
    stack.callback(stop)
    deadline = time.monotonic() + 5
    while not os.path.ismount(root):
        if proc.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError(f"could not mount {root} with {helper}, check /dev/fuse")
        time.sleep(0.002)
    mounted = True
