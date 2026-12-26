"""Compile an explicit set of Gateway API HTTPRoutes for one local listener."""
import json
from pathlib import Path
import re
import sys

import yaml


def only(obj, *allowed):
    if not isinstance(obj, dict) or set(obj).difference(allowed):
        raise ValueError(f"expected only {allowed}")


def dns(name):
    label = r"[a-z0-9](?:[-a-z0-9]{0,61}[a-z0-9])?"
    if not isinstance(name, str) or len(name) > 253 or not all(re.fullmatch(label, part) for part in name.split(".")):
        raise ValueError(f"invalid DNS name {name!r}")
    return name


def compile_routes(documents, listener, upstream_tls, *, version_header=None):
    routes = {}
    used = set()
    for doc in documents:
        if doc is None:
            continue
        if doc.get("apiVersion") != "gateway.networking.k8s.io/v1" or doc["kind"] != "HTTPRoute":
            raise ValueError("supply only v1 HTTPRoute documents")
        ns = dns(doc["metadata"].get("namespace", "default"))
        spec = doc["spec"]
        only(spec, "parentRefs", "hostnames", "rules")
        parent, = spec["parentRefs"]
        only(parent, "group", "kind", "namespace", "name", "sectionName")
        if (parent.get("group", "gateway.networking.k8s.io") != "gateway.networking.k8s.io" or
                parent.get("kind", "Gateway") != "Gateway" or
                [parent.get("namespace", ns), parent["name"], parent["sectionName"]] != listener.split("/")):
            raise ValueError(f"expected parent Gateway and section {listener}")
        if any(not isinstance(spec.get(k), list) or not spec[k] for k in ("hostnames", "rules")):
            raise ValueError("explicit hostnames and rules required")
        for rule in spec["rules"]:
            only(rule, "matches", "backendRefs", "name")
            target, = rule["backendRefs"]
            only(target, "group", "kind", "name", "namespace", "port", "weight")
            port = target["port"]
            if (target.get("group", "") or target.get("kind", "Service") != "Service" or
                    target.get("namespace", ns) != ns or target.get("weight", 1) != 1 or
                    type(port) is not int or not 1 <= port <= 65535):
                raise ValueError("expected one local Service and a valid port")
            service = dns(target["name"])
            key = f"{ns}/{service}:{port}"
            used.add(key)
            identity = dns(upstream_tls[key]) if key in upstream_tls else None
            backend = [ns, service, port, identity]
            matches = rule.get("matches", [{}])
            if not matches:
                raise ValueError("empty matches")
            for match in matches:
                only(match, "path")
                path = match.get("path", {})
                only(path, "value", "type")
                kind = {"PathPrefix": "prefix", "Exact": "exact"}.get(path.get("type", "PathPrefix"))
                if not kind:
                    raise ValueError("expected an Exact or PathPrefix match")
                value = path.get("value", "/")
                if (not isinstance(value, str) or len(value) > 4096 or
                        not re.fullmatch(r"/[A-Za-z0-9._~/-]*", value) or "//" in value or "/." in value):
                    raise ValueError(f"unsupported path {value!r}")
                if kind == "prefix":
                    value = value.rstrip("/") or "/"
                for host in spec["hostnames"]:
                    table = routes.setdefault(dns(host), {"exact": {}, "prefix": {}})[kind]
                    if value in table:
                        raise ValueError(f"ambiguous {kind} route {host}{value}")
                    table[value] = backend
    if not routes or set(upstream_tls) - used:
        raise ValueError("no routes or unused backend TLS identities")
    table = {"hosts": routes, "tls": int(bool(upstream_tls))}
    if version_header is not None:
        if not re.fullmatch(r"[a-zA-Z0-9]+-Version", version_header):
            raise ValueError("expected an application version header")
        table["versionHeader"] = version_header
    return table


if __name__ == "__main__":
    output, listener, tls, version, *sources = sys.argv[1:]
    documents = (doc for src in sources for doc in yaml.safe_load_all(Path(src).read_text()))
    table = compile_routes(documents, listener, json.loads(tls), version_header=version or None)
    Path(output).write_text(json.dumps(table, sort_keys=True, separators=(",", ":")) + "\n")
