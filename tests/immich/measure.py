"""Measure the live server and runtime processes in a dedicated guest."""
import json
import os
from pathlib import Path
import sys
import time


def sample(memory=False):
    ticks = pss = 0
    # Bazel may stage the executable under a different basename. Track
    # the actual cluster PID and fail the run if the server disappears.
    server = Path("/proc") / os.environ["K8S_IR_PID"]
    processes = [server]
    for path in Path("/proc").glob("[0-9]*/comm"):
        try:
            if path.read_text().strip() == "crun":
                processes.append(path.parent)
        except (FileNotFoundError, ProcessLookupError):
            continue
    for process in processes:
        fields = (process / "stat").read_text().rsplit(")", 1)[1].split()
        ticks += int(fields[11]) + int(fields[12])
        if memory:
            lines = (process / "smaps_rollup").read_text().splitlines()
            pss += int(next(line.split()[1] for line in lines if line.startswith("Pss:")))
    if memory:
        print("Cluster PSS (KiB)", pss, flush=True)
    return time.monotonic(), ticks


def measure(label, operation):
    start, before = sample()
    operation()
    end, after = sample()
    print(json.dumps({"mode": os.environ["K8S_IR_NETWORK"], "phase": label,
                      "elapsed_s": round(end - start, 4),
                      "cluster_cpu_ms": (after - before) * 1000 / os.sysconf("SC_CLK_TCK")}),
          file=sys.stderr, flush=True)


def idle():
    time.sleep(12)
    sample(memory=True)
    measure("idle", lambda: time.sleep(30))


def downloads(request, path, original):
    def read(count):
        for _ in range(count):
            assert request(path) == original
    read(50)
    for _ in range(3):
        measure("1000 downloads", lambda: read(1000))
