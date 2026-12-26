"""Generate storage and entry points for the single event-loop connection."""
import re
import sys
from pathlib import Path


def emit(name, data):
    if b"\0" in data:
        raise ValueError(f"{name}: embedded NUL in SQL")
    literal = "".join(f"\\{b:02X}" for b in data)
    print(f'@{name} = constant [{len(data) + 1} x i8] c"{literal}\\00"')


def sources(paths, arch):
    groups = {}
    for path in paths:
        name = path.stem.split(".")[-1]
        if not re.fullmatch("[a-z_][a-z_0-9]*", name):
            raise ValueError(f"invalid SQL symbol in {path}")
        groups.setdefault(name, []).append(path.read_bytes().replace(b"@ARCH@", arch.encode()))
    groups["schema"].append(b"COMMIT;")
    # Omit mutation-only sections from GET requests.
    read = []
    writing = False
    for line in b"\n".join(groups["dispatch"]).splitlines():
        if line == b"-- write-only":
            assert not writing
            writing = True
        elif line == b"-- end-write":
            assert writing
            writing = False
        elif not writing:
            read.append(line)
    assert not writing
    groups["read_dispatch"] = read
    return {name: b"\n".join(parts) for name, parts in groups.items()}


def generate(sql, statements, scripts):
    # Bootstrap and schema are executed before this initializer. Check
    # every other SQL group in the build, even feature-specific queries.
    queries = sql.keys() - {"schema", "bootstrap"}
    cached = statements | scripts
    if statements & scripts or not cached <= queries:
        raise ValueError(f"invalid program configuration: {statements & scripts | (cached - queries)}")
    for name, data in sql.items():
        emit(name, data)
    print("declare i1 @sql_compile(ptr, ptr, ptr, i64, ptr)")
    print("declare i1 @sql_execute(ptr, ptr, ptr)")
    prepare = {}
    for name in sorted(queries):
        emit("label_" + name, name.encode())
        if name in statements:
            print(f"@sql_{name} = global ptr null")
            size = 1
        else:
            # SQLite's tail pointer determines actual statement boundaries.
            # Semicolons in strings and comments only increase the upper bound.
            size = sql[name].count(b";") + 1
            print(f"@sql_{name} = internal global [{size + 1} x ptr] zeroinitializer")
        prepare[name] = (f"call i1 @sql_compile(ptr %db, ptr @{name}, ptr @sql_{name}, "
                         f"i64 {size}, ptr @label_{name})")
        if name in scripts:
            print(f"""define i1 @run_{name}(ptr %db, ptr %row) {{
  %first = load ptr, ptr @sql_{name}
  %cold = icmp eq ptr %first, null
  br i1 %cold, label %compile, label %run
compile:
  %ready = {prepare[name]}
  br i1 %ready, label %run, label %fail
fail:
  ret i1 false
run:
  %ok = call i1 @sql_execute(ptr %db, ptr @sql_{name}, ptr %row)
  ret i1 %ok
}}""")

    def prepare_group(names):
        for name in sorted(names):
            print(f"""  %ok_{name} = {prepare[name]}
  br i1 %ok_{name}, label %next_{name}, label %fail
next_{name}:""")

    print("define i1 @prepare_sql(ptr %db, i1 %check) {")
    prepare_group(statements)
    print("  br i1 %check, label %validate, label %done\nvalidate:")
    prepare_group(queries - statements)
    print("  br label %done\ndone:\n  ret i1 true\nfail:\n  ret i1 false\n}")


if __name__ == "__main__":
    statements, scripts = (set(arg.split(",")) - {""} for arg in sys.argv[2:4])
    generate(sources(map(Path, sys.argv[4:]), sys.argv[1]), statements, scripts)
