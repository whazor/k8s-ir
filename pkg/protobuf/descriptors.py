"""Generate indexed LLVM field tables for reachable Kubernetes proto2 messages."""
import re
import sys
from pathlib import Path

messages = {}
for source in sys.argv[2:]:
    text = re.sub(r"//[^\n]*", "", Path(source).read_text())
    for name, body in re.findall(r"message (\w+) \{([^}]*)\}", text):
        fields = {}
        for line in body.split(";"):
            if not line.strip():
                continue
            match = re.fullmatch(r"(?:(optional|repeated) )?([\w., <>]+) (\w+) = (\d+)", line.strip())
            assert match, line
            label, typ, key, number = match.groups()
            if typ.startswith("map"):
                assert typ.startswith("map<string, ")
                item = typ[12:-1].split(".")[-1]
                typ = "Map_" + item
                messages[typ] = {1: ("key", "string", False), 2: ("value", item, False)}
            if key.startswith("xKubernetes"):
                key = re.sub("[A-Z]", lambda m: "-" + m[0].lower(), key)
            if name == "JSONSchemaProps" and key in ("schema", "ref"):
                key = "$" + key
            fields[int(number)] = (key, typ.split(".")[-1], label == "repeated")
        messages[name] = fields

print(Path(sys.argv[1]).read_text())
scalars = {"int32": 1, "int64": 1, "bool": 2, "string": 3, "bytes": 4, "double": 5}
pending = ["ConfigMap", "Secret", "CustomResourceDefinition", "DeleteOptions", "TypeMeta"]
seen = set()
while pending:
    name = pending.pop()
    if name in seen:
        continue
    seen.add(name)
    fields = messages[name]
    size = max(fields, default=0)
    table = [f"%field {{ ptr null, i32 {size}, ptr null }}"] + ["%field zeroinitializer"] * size
    for number, (key, typ, repeat) in fields.items():
        symbol = f"@f_{name}_{number}"
        child = "null"
        flag = scalars.get(typ)
        if typ == "Time":
            # Timestamps on object creation are assigned by the server.
            continue
        if flag is None:
            pending.append(typ)
            child = "@pb_" + typ
            flag = 8 if typ.startswith("Map_") else 7
        if name == "JSON":
            flag = 6
        if repeat:
            flag |= 16
        if name in ("JSON", "JSONSchemaPropsOrArray", "JSONSchemaPropsOrBool"):
            flag |= 32
        if name in ("JSONSchemaProps", "ObjectMeta") and typ in ("string", "bool") and not repeat:
            flag |= 64
        print(f'{symbol} = private constant [{len(key)+1} x i8] c"{key}\\00"')
        table[number] = f"%field {{ ptr {symbol}, i32 {flag}, ptr {child} }}"
    print(f"@pb_{name} = private constant [{size+1} x %field] [{', '.join(table)}]")
