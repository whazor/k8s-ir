"""Summarize paired guest runs, weighting each fresh guest equally."""
import json
import sys
from pathlib import Path
from statistics import median


def summarize(guests):
    print("Stack    Phase    req/s    p50 us    p95 us    Guest CPU ms/1k    Engine CPU ms/1k    Timeouts")
    for mode, engine in [("ir", "server"), ("cilium", "cilium")]:
        runs = [r for r in guests if r["stack"] == mode]
        if not runs:
            continue
        for phase in ["open", "l4", "http"]:
            def typical(metric, phase=phase, runs=runs):
                return median(median(metric(b) for b in r["phases"][phase]) for r in runs)

            batches = [b for r in runs for b in r["phases"][phase]]
            timeouts = sum(b["timeouts"] for b in batches)
            delivered = sum(b["n"] for b in batches) - timeouts
            rps = delivered / sum(b["seconds"] for b in batches)
            p50 = typical(lambda b: b["p50_us"])
            p95 = typical(lambda b: b["p95_us"])
            cpu = 1000 * sum(b["cpu_ms"]["guest"] for b in batches) / delivered
            userspace = 1000 * sum(b["cpu_ms"][engine] for b in batches) / delivered
            print(f"{mode:8} {phase:6} {rps:7.0f} {p50:9.1f} {p95:9.1f} {cpu:18.1f} {userspace:19.1f} {timeouts:11}")
        pss = median(r["pss_kib"][engine] / 1024 for r in runs)
        idle = median(r["idle_ms_10s"][engine] for r in runs)
        print(f"{mode} ({len(runs)} guests)   {engine} PSS {pss:.1f} MiB   CPU over 10 idle seconds {idle:.0f} ms")


if __name__ == "__main__":
    summarize([json.loads(Path(path).read_text()) for path in sys.argv[1:]])
