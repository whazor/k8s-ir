"""PID 1 in an opt-in rootless Pod. Checkpoint a stopped child or resume it."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

criu, mode, *command = sys.argv[1:]
images = Path("/checkpoint/images")
log = Path("/tmp/criu.log")


def checkpoint(*args):
    result = subprocess.run([criu, mode, "--unprivileged", "--shell-job", "--no-default-config",
                             "-D", images, "-o", log, *args], timeout=30)
    if result.returncode:
        if log.exists():
            print(log.read_text(), file=sys.stderr)
        sys.exit(result.returncode)


start = time.monotonic()
if mode == "dump":
    images.mkdir()
    # Reserve low PIDs for CRIU in the new PID namespace.
    for _ in range(3):
        subprocess.run(["/bin/true"], check=True)
    stderr = Path("/checkpoint/stderr")
    with stderr.open("wb") as errors, subprocess.Popen(command, start_new_session=True, stdin=subprocess.DEVNULL,
                          stdout=subprocess.DEVNULL, stderr=errors) as child:
        _, status = os.waitpid(child.pid, os.WUNTRACED)
        if not os.WIFSTOPPED(status) or os.WSTOPSIG(status) != signal.SIGSTOP:
            child.kill()
            print(stderr.read_text(errors="replace"), file=sys.stderr)
            raise RuntimeError(f"child must signal SIGSTOP at its checkpoint, got {status}")
        try:
            checkpoint("-t", str(child.pid))
        finally:
            child.kill()
else:
    subprocess.run(command, check=True, timeout=30)
    checkpoint("-d", "--pidfile", "/tmp/restored")
    pid = int(Path("/tmp/restored").read_text())
    os.kill(pid, signal.SIGCONT)
    _, status = os.waitpid(pid, 0)
    if status:
        raise RuntimeError(f"resumed process exited with {os.waitstatus_to_exitcode(status)}")
print(f"process {mode} {(time.monotonic()-start)*1000:.1f} ms")
