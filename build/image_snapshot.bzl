"""Extract a pinned OCI catalog once, preserving Unix modes and image symlinks."""

def _snapshot(ctx):
    # A generated tree artifact would normalize permissions and force copy-up
    # of every binary to restore its mode. Repository files keep OCI modes.
    index = ctx.path(ctx.attr.index)
    tools = json.decode(ctx.read(ctx.attr.tools))
    prepare = ctx.path(ctx.attr.prepare)
    ctx.watch(prepare)
    ctx.watch(index)
    result = ctx.execute([tools["PYTHON"] + "/bin/python3", "-B", prepare, "--snapshot", index, ctx.path("store")])
    if result.return_code:
        fail(result.stderr)
    ctx.file("BUILD.bazel", 'exports_files(["store/catalog.json", "inputs.json"])')
    # Include the immutable blob digests and extractor in the test action key.
    ctx.file("inputs.json", json.encode([ctx.read(index), ctx.read(prepare), tools["PYTHON"]]))

image_snapshot = repository_rule(
    implementation = _snapshot,
    attrs = {
        "index": attr.label(mandatory = True),
        "prepare": attr.label(default = "//tools/oci:prepare.py"),
        "tools": attr.label(mandatory = True),
    },
)
