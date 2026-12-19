"""Discover individual tests directly from the pinned upstream binary."""

def _discover(ctx):
    python = json.decode(ctx.read(ctx.attr.tools))["PYTHON"] + "/bin/python3"
    runner = ctx.path(ctx.attr.runner)
    script = ctx.path(ctx.attr.script)
    ctx.watch(runner)
    ctx.watch(script)
    result = ctx.execute([python, "-B", script, runner, str(ctx.attr.expected)], quiet = True)
    if result.return_code:
        fail(result.stderr)
    ctx.file("BUILD.bazel", "")
    ctx.file("cases.bzl", result.stdout)

conformance_cases = repository_rule(
    implementation = _discover,
    attrs = {
        "script": attr.label(default = "//build:conformance.py"),
        "runner": attr.label(mandatory = True),
        "tools": attr.label(mandatory = True),
        "expected": attr.int(mandatory = True),
    },
)
