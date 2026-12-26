"""Keep a local branch alive while a command exercises fresh copies of the same seed."""

import argparse
import os
import statistics
import subprocess
import time
from pathlib import Path

import apple_vm


def measure(work: Path, command: list[str], rounds: int, cpus: int) -> None:
    if rounds < 1 or not command:
        raise ValueError("Supply at least one round and a client command")
    samples = []
    with apple_vm.branches(work, 1, cpus=cpus) as (local,):
        for index in range(rounds):
            start = time.monotonic()
            with apple_vm.branches(work, 1, cpus=cpus) as (test,):
                ready = time.monotonic()
                subprocess.run(
                    command,
                    env=dict(
                        os.environ,
                        K8S_IR_LOCAL_PORT=str(local),
                        K8S_IR_TEST_PORT=str(test),
                    ),
                    check=True,
                )
                done = time.monotonic()
            end = time.monotonic()
            samples.append(end - start)
            print(
                f"round {index + 1} restore={ready - start:.3f}s "
                f"client={done - ready:.3f}s release={end - done:.3f}s "
                f"total={samples[-1]:.3f}s",
                flush=True,
            )
    print(f"median per fresh branch {statistics.median(samples):.3f}s")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rounds", type=int, default=2)
    parser.add_argument("--cpus", type=int, choices=range(1, 5), default=1)
    parser.add_argument("work", type=Path)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    measure(args.work, args.command, args.rounds, args.cpus)
