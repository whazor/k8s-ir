"""Compile pinned upstream expectations offline, without the cluster discovery code."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path


def action(other=True, path="/", post=False, token=False, client=True):
    return {
        "Src": {"kind": "client" if client else "unselected", **({"other": "client"} if other else {})},
        "Dst": {"kind": "echo", "other" if post else "first": "echo"},
        "Headers": {"X-Very-Secret-Token": "42"} if token else {},
        "Path": path,
        "Method": "POST" if post else "GET",
    }


# Each callback receives just the single-node Pod-to-echo portion of its scenario.
cases = {
    "client_egress_to_echo_deny": ("client_egress_to_echo_deny", [action(client=False), action()]),
    "echo_ingress_from_other_client_deny": ("echo_ingress_from_other_client_deny", [action(False), action()]),
    "echo_ingress": ("echo_ingress_from_other_client", [action(), action(False)]),
    "echo_ingress_l7": (
        "echo_ingress_l7_http",
        [action(False), action(path="/public"), action(path="/private"), action(path="/private", token=True)],
    ),
    "client_egress_l7_method": (
        "client_egress_l7_http_method",
        [action(other, path, post) for other in (False, True) for path in ("/public", "/private") for post in (False, True)],
    ),
}


def callback(src):
    # The source hashes pin the exact callback boundaries. Never translate
    # their predicates or fall back to our own expected results.
    if src.stem == "echo_ingress_l7":
        body = src.read_text().split("func expectation(", 1)[1].split("\n}", 1)[0]
    else:
        body = src.read_text().split("WithExpectations(func(", 1)[1].split("\n\t\t})", 1)[0]
    return "func(" + body + "\n}"


go, main, check, *sources = sys.argv[1:]
assert {Path(s).stem for s in sources} == set(cases)
with tempfile.TemporaryDirectory() as work:
    root = Path(work)
    (root / "go.mod").write_text("module oracle\n\ngo 1.22\n")
    (root / "check").mkdir()
    shutil.copyfile(main, root / "main.go")
    shutil.copyfile(check, root / "check/check.go")
    with (root / "upstream.go").open("w") as out:
        print("// SPDX-License-Identifier: Apache-2.0\n// Copyright Authors of Cilium", file=out)
        print("// Modified by k8s-ir to run extracted expectation callbacks with a local test adapter.", file=out)
        print('package main\nimport "oracle/check"', file=out)
        print("var expectations = map[string]func(*check.Action)(check.Result,check.Result){", file=out)
        for src in map(Path, sources):
            print(json.dumps(cases[src.stem][0]) + ": " + callback(src) + ",", file=out)
        print("}", file=out)
    subprocess.run(
        [go, "run", "-p=2", "."],
        env=dict(
            os.environ,
            GOCACHE=str(root / "cache"),
            GOPATH=str(root / "path"),
            GOMAXPROCS="2",
            GOPROXY="off",
            GOTOOLCHAIN="local",
            CGO_ENABLED="0",
        ),
        cwd=root,
        input=json.dumps(dict(cases.values())).encode(),
        check=True,
    )
