"""Embed the runtime tool paths and the compiled eBPF program."""
import sys
from pathlib import Path


def emit(name, data):
    literal = "".join(f"\\{b:02X}" for b in data)
    print(f'@{name} = constant [{len(data) + 1} x i8] c"{literal}\\00"')


emit("crun", sys.argv[1].encode())
emit("ip", sys.argv[2].encode())
obj = Path(sys.argv[3]).read_bytes()
emit("connect4_elf", obj)
print(f"@connect4_len = constant i64 {len(obj)}")
