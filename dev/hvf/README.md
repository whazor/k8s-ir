# Branch a local Linux test environment on Apple Silicon

This experimental monitor runs trusted test code only. It needs a Mac with Apple Silicon and macOS 15 or later.
It uses Hypervisor.framework, up to four virtual CPUs, 5 GiB of RAM and a 4 GiB ext4 disk.
The guest has loopback and internal Pod networks. It has no external network interface.
Each restored process exposes one guest service on a separate ephemeral Mac loopback port.

## Prepare a fixture

Use a private directory on APFS. Allow room for the archive, disk and RAM image.
Use Python 3.12 or later and install the Apple command line tools and `mke2fs`.
`apple_vm.py` looks for these local Nix store outputs.
Set the variables to specify other paths.

| Variable | Input |
| --- | --- |
| `BRANCH_LINUX` | Linux 6.1.143 ARM64 kernel directory with `Image` and compressed modules in `lib/modules` |
| `BRANCH_BUSYBOX` | Static ARM64 Linux BusyBox with `devmem` |
| `BRANCH_DTC` | Mac device tree compiler |

Supply an uncompressed GNU tar archive of a trusted Alpine ARM64 runtime.
Include Python at `/usr/bin/python3.12`, its libraries and the workload under `/home/worker`.
Include the k8s-ir server, `crun`, `ip` and their libraries for Pod tests.
Use a separate `start.py` as the guest entry point.
The entry point runs as user 501.
For a trusted test that needs kernel privileges, supply only `start-as-root.py` instead.
That entry point runs as root inside the disposable Linux guest.
Both modes use `/home/worker` as the fixture directory.
It must start the workload, wait for readiness, print `ready <port>` to standard output and stay alive.
Write diagnostics to standard error.

## Create and restore a template

```python
import tempfile
from pathlib import Path
import apple_vm

with tempfile.TemporaryDirectory() as directory:
    work = Path(directory)
    apple_vm.build(work)
    apple_vm.pack(work, Path("rootfs.tar"))
    apple_vm.seed(work, {"start.py": Path("start.py")})
    with apple_vm.branches(work, 2) as ports:
        print(ports)
        # Drive both ports concurrently here. The context owns all VM processes.
```

The boot helper extracts the archive in Linux to preserve case, ownership and links.
The seed boots an APFS copy of that filesystem.
The guest stops on a device read after the workload declares readiness.
The monitor creates all four virtual CPUs before boot to fix the interrupt controller topology.
Linux boots on CPU 0. The other three host threads wait until Linux requests their CPUs.
The monitor saves CPU 0, the interrupt controller, timer and virtual disk queue.
Pass `cpus=2` or `cpus=4` to `apple_vm.branches` to enable extra CPUs per guest after restore.
The default is one CPU. Rebuild old templates before you request more CPUs.
The guest checks its CPU affinity before it reports readiness.
This measures CPU scaling for a warm workload. The initial workload still starts on one CPU.
Each restore maps the same RAM and disk files privately.
The monitor completes the pending read and supplies a fresh communication buffer.
All branches start before the host waits for their ports.
Each VM accepts connections only through its own local listener.
Closing the context discards private writes.

## Measure a local branch and fresh test branches

Use a private template you prepared above. Supply a client command that fails on an incorrect result.

```sh
python3 dev/hvf/benchmark.py --rounds 2 "$work" -- python3 client.py
```

The client gets two loopback ports in its environment.
`K8S_IR_LOCAL_PORT` stays live across rounds.
`K8S_IR_TEST_PORT` points to a new restore of the original template each round.
Use a fixture with known state. Change a key in the local service and verify that each test still sees the original value.
Write a second key in the test branch. Verify that neither the local service nor the next test sees that write.

The report separates restore, client execution and teardown.
The median includes all three phases. It excludes template preparation and the initial local restore.
Readiness means the monitor resumed the guest. The client must check application readiness.

## Limits

Keep checkpoints local. They contain process memory, test credentials, keys and database contents.
Use only your own trusted templates. The directory includes an executable.
The monitor implements only the hardware these fixtures need.
It provides no security boundary for untrusted images.
A restore updates wall time and mixes new entropy into the kernel.
Applications still inherit any cached identifiers and random state. Use synthetic data.
Create a new template after changes to the runtime, guest files or machine configuration.
No external connections can cross a checkpoint.
