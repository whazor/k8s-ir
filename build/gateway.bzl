"""Compile routes independently of the server binary and local credentials."""
load("@tools//:paths.bzl", "PYTHON", "YAML_PATH")

def _gateway(ctx):
    output = ctx.actions.declare_file(ctx.label.name + ".json")
    ctx.actions.run(
        executable = PYTHON + "/bin/python3",
        arguments = ["-B", ctx.file._compiler.path, output.path, ctx.attr.listener,
                     json.encode(ctx.attr.upstream_tls), ctx.attr.version_header] + [src.path for src in ctx.files.srcs],
        inputs = [ctx.file._compiler] + ctx.files.srcs,
        outputs = [output],
        env = {"PYTHONPATH": YAML_PATH},
        execution_requirements = {"no-remote": "1"},
        mnemonic = "CompileHTTPRoutes",
    )
    return [DefaultInfo(files = depset([output]))]

k8s_gateway = rule(
    implementation = _gateway,
    attrs = {
        "srcs": attr.label_list(allow_files = True, mandatory = True),
        "listener": attr.string(mandatory = True, doc = "namespace/gateway/section"),
        "upstream_tls": attr.string_dict(doc = "Map namespace/service:port to the backend certificate hostname."),
        "version_header": attr.string(doc = "Optional application header such as Example-Version."),
        "_compiler": attr.label(default = "//build:routes.py", allow_single_file = True),
    },
)
