"""Build the whole static site as one directory for preview or publication."""

load("@docs_tools//:tools.bzl", "PYTHON")

def _site(ctx):
    site = ctx.actions.declare_directory("site")
    ctx.actions.run(
        executable = PYTHON,
        arguments = ["-B", ctx.file.builder.path, site.path] + [f.path for f in ctx.files.assets],
        inputs = ctx.files.srcs + ctx.files.assets + [ctx.file.builder],
        outputs = [site],
        execution_requirements = {"no-remote-exec": "1"},
        mnemonic = "BuildDocs",
    )
    return [DefaultInfo(files = depset([site]), runfiles = ctx.runfiles(files = [site]))]

docs_site = rule(
    implementation = _site,
    attrs = {
        "builder": attr.label(allow_single_file = True),
        "srcs": attr.label_list(allow_files = True),
        "assets": attr.label_list(allow_files = True),
    },
)
