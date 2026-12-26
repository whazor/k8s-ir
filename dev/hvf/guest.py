"""PID 1 in the disposable guest. Checkpoint after the workload publishes a port."""

import ctypes
import mmap
import os
import select
import socket
import subprocess
import time

# The monitor reads the doorbell only at a VM exit. The data window is separate
# from the snapshot, so no client traffic can be inherited by another branch.
CHUNK = 16384
with open("/dev/mem", "r+b", buffering=0) as device:
    control = mmap.mmap(device.fileno(), 4096, offset=0x10000000)
    window = mmap.mmap(device.fileno(), CHUNK, offset=0x20000000)
regs = (ctypes.c_uint32 * 6).from_buffer(control)
# Device mappings require aligned loads and stores on ARM. Make both
# addresses and the copy length page aligned, even for short TLS records.
scratch = mmap.mmap(-1, CHUNK)
normal = ctypes.addressof(ctypes.c_char.from_buffer(scratch))
device_address = ctypes.addressof(ctypes.c_char.from_buffer(window))


def serve(port: int) -> None:
    sockets = {}
    outgoing = {}
    regs[4] = 1
    while True:
        work = False
        for _ in range(32):
            msg = regs[1]
            if not msg:
                break
            work = True
            slot, size = divmod(msg, 65536)
            if size == 65535:
                s = socket.create_connection(("127.0.0.1", port), timeout=3)
                s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                sockets[slot] = s
            elif size == 0:
                sockets.pop(slot).close()
                outgoing.pop(slot, None)
            else:
                ctypes.memmove(normal, device_address, CHUNK)
                try:
                    sockets[slot].sendall(scratch[:size])
                except (ConnectionError, TimeoutError):
                    regs[1] = slot << 16
                    sockets.pop(slot).close()
                    outgoing.pop(slot, None)
        readable, _, _ = select.select(list(sockets.values()), [], [], 0)
        for slot, s in list(sockets.items()):
            if slot in outgoing:
                data = outgoing[slot]
            elif s in readable:
                try:
                    data = s.recv(CHUNK)
                except ConnectionResetError:
                    data = b""
            else:
                continue
            work = True
            scratch[: len(data)] = data
            ctypes.memmove(device_address, normal, CHUNK)
            regs[1] = (slot << 16) | len(data)
            if not data:
                sockets.pop(slot).close()
            elif regs[2] < len(data):
                outgoing[slot] = data[regs[2] :]
            else:
                outgoing.pop(slot, None)
        if not work:
            time.sleep(0.00025)


# Only trusted, offline fixtures such as the kernel network tests need guest root.
home = "/home/worker"
entry = "/payload/start.py"
if not os.path.exists(entry):
    entry = "/payload/start-as-root.py"
    if not os.path.isfile(entry):
        raise RuntimeError("Missing VM workload")
    uid, user = 0, "root"
else:
    uid, user = 501, "worker"
os.environ.update(
    HOME=home,
    PATH="/usr/bin:/sbin:/bin",
    USER=user,
    LOGNAME=user,
    PYTHONDONTWRITEBYTECODE="1",
)
os.makedirs(home + "/.cache", exist_ok=True)
os.chown(home, uid, uid)
subprocess.run(
    ["/bin/busybox", "chown", "-R", f"{uid}:{uid}", home + "/.cache"], check=True
)
proc = subprocess.Popen(
    ["/usr/bin/python3", "-u", entry],
    cwd=home,
    stdout=subprocess.PIPE,
    text=True,
    user=uid,
    group=uid,
    extra_groups=[],
)
line = proc.stdout.readline()
if not line.startswith("ready "):
    raise RuntimeError(f"No port from guest workload: {line!r}")
port = int(line.split()[1])
print("Workload ready", port)
if regs[0] != 1:
    raise RuntimeError("Bad resume")
ctypes.memmove(normal, device_address, CHUNK)
with open("/dev/urandom", "wb", buffering=0) as rng:
    rng.write(scratch[:64])
time.clock_settime(time.CLOCK_REALTIME, regs[3])
# maxcpus=1 keeps the checkpoint single-core. Online secondaries only after restore.
cpus = regs[5]
for index in range(1, cpus):
    with open(f"/sys/devices/system/cpu/cpu{index}/online", "w") as control_file:
        control_file.write("1\n")
if os.sched_getaffinity(0) != set(range(cpus)):
    raise RuntimeError(f"Unexpected CPU affinity: {os.sched_getaffinity(0)}")
print(f"Guest CPUs online: {cpus}", flush=True)
serve(port)
