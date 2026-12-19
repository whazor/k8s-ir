"""Summarize paired guest runs, weighting each fresh guest equally."""
import json
import sys
from pathlib import Path
from statistics import median


def resource_usage(window):
    """Average VM CPU and typical memory footprint for one fixed-load window."""
    samples = window["samples"]
    elapsed = samples[-1]["time"] - samples[0]["time"]
    if len(samples) != 13 or abs(elapsed - 60) > 0.1:
        raise ValueError(f"expected a complete 60-second window, got {len(samples)} samples over {elapsed}s")
    ticks = samples[-1]["busy_ticks"] - samples[0]["busy_ticks"]
    cpu = 1000 * ticks / window["ticks_per_second"] / elapsed
    memory = median(sample["used_kib"] for sample in samples) / 1024
    return cpu, memory


def report_resources(mode, runs):
    for rate in (0, 100):
        windows = []
        for run in runs:
            window, = [w for w in run["resources"] if w["rps"] == rate]
            windows.append(resource_usage(window))
        cpu, memory = zip(*windows)
        print(f"{mode} VM at {rate} req/s ({len(runs)} guests)"
              f"   CPU {median(cpu):.2f} mCPU [{min(cpu):.2f}–{max(cpu):.2f}]"
              f"   memory {median(memory):.1f} MiB [{min(memory):.1f}–{max(memory):.1f}]")


def summarize(guests):
    if len({"resources" in guest for guest in guests}) > 1:
        raise ValueError("Summarize legacy throughput runs and fixed-load runs separately")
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

        if "resources" in runs[0]:
            report_resources(mode, runs)
            continue

        # Older throughput reports contain a single PSS sample and a 10-second idle delta.
        def stack_total(run, metric):
            counters = run[metric]
            return counters[engine] + counters.get("runtime", 0)

        pss = median(r["pss_kib"][engine] / 1024 for r in runs)
        idle = median(r["idle_ms_10s"][engine] for r in runs)
        print(f"{mode} ({len(runs)} guests)   {engine} PSS {pss:.1f} MiB   CPU over 10 idle seconds {idle:.0f} ms")
        stack_pss = median(stack_total(r, "pss_kib") / 1024 for r in runs)
        stack_idle = median(stack_total(r, "idle_ms_10s") / 10 for r in runs)
        guest_idle = median(r["idle_ms_10s"]["guest"] / 10 for r in runs)
        print(f"{mode} including runtime   PSS {stack_pss:.1f} MiB   process idle CPU {stack_idle:.1f} mCPU"
              f"   VM idle CPU {guest_idle:.1f} mCPU")


if __name__ == "__main__":
    summarize([json.loads(Path(path).read_text()) for path in sys.argv[1:]])
