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
roots = [
    "ConfigMap", "Secret", "CustomResourceDefinition", "DeleteOptions", "Service",
    "Deployment", "Pod", "Lease", "ServiceAccount", "Role", "RoleBinding", "PersistentVolumeClaim", "Job", "PodDisruptionBudget",
]
# Keep envelope dispatch and the set of emitted field tables in sync.
for kind in roots:
    print(f'@kind_{kind} = private constant [{len(kind)+1} x i8] c"{kind}\\00"')
print("define internal ptr @schema_for(ptr %kind) {")
previous = "null"
for kind in roots:
    print(f"  %cmp_{kind} = call i32 @c_strcmp(ptr %kind, ptr @kind_{kind})")
    print(f"  %eq_{kind} = icmp eq i32 %cmp_{kind}, 0")
    print(f"  %is_{kind} = select i1 %eq_{kind}, ptr @pb_{kind}, ptr {previous}")
    previous = "%is_" + kind
print(f"  ret ptr {previous}")
print("}")
pending = roots + ["TypeMeta"]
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
        if typ in ("Time", "MicroTime"):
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
        if name in ("Quantity", "JSON", "JSONSchemaPropsOrArray", "JSONSchemaPropsOrBool"):
            flag |= 32
        if name in ("JSONSchemaProps", "ObjectMeta") and typ in ("string", "bool") and not repeat:
            flag |= 64
        if typ == "string" and key in ("workingDir", "hostname", "nodeName", "clusterIP", "volumeName", "subPath", "subPathExpr", "serviceAccountName"):
            flag |= 64
        # Kubernetes embeds these protobuf messages inline in JSON.
        if (typ, key) in (("VolumeSource", "volumeSource"), ("LocalObjectReference", "localObjectReference"), ("ProbeHandler", "handler")):
            flag |= 128
        print(f'{symbol} = private constant [{len(key)+1} x i8] c"{key}\\00"')
        table[number] = f"%field {{ ptr {symbol}, i32 {flag}, ptr {child} }}"
    print(f"@pb_{name} = private constant [{size+1} x %field] [{', '.join(table)}]")
