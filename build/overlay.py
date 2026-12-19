"""Private, rootless Linux OverlayFS mounts for the cluster runner."""
import ctypes
import os
from pathlib import Path

libc = ctypes.CDLL(None, use_errno=True)
MS_PRIVATE = 1 << 18
MS_REC = 1 << 14
MS_NOSUID = 2
MS_NODEV = 4


def check(rc):
    if rc:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error))


def isolate():
    uid, gid = os.getuid(), os.getgid()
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
        options = f"lowerdir={layers},upperdir={upper.name},workdir={work.name},userxattr"
        check(libc.mount(b"overlay", os.fsencode(root), b"overlay",
                         MS_NOSUID | MS_NODEV, os.fsencode(options)))
    finally:
        os.chdir(cwd)
    stack.callback(unmount, root)


def unmount(root):
    check(libc.umount(os.fsencode(root)))
