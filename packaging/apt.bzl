load("@deb_tools//:tools.bzl", "DPKG")
load("@tools//:paths.bzl", "ARCH", "PYTHON", "TEST_PATH")

def _apt(ctx):
    repo = ctx.actions.declare_directory("apt")
    ctx.actions.run(
        executable = PYTHON + "/bin/python3",
        arguments = ["-B", ctx.file._builder.path, repo.path, DPKG, ARCH, ctx.var.get("DEB_VERSION", "0.0.0~dev")] +
                    [f.path for f in ctx.files.srcs],
        env = {"PATH": TEST_PATH, "SOURCE_DATE_EPOCH": "0"},
        inputs = ctx.files.srcs + [ctx.file._builder],
        outputs = [repo],
        execution_requirements = {"no-remote": "1"},
        mnemonic = "BuildAptRepository",
    )
    return [DefaultInfo(files = depset([repo]))]

apt_repository = rule(
    implementation = _apt,
    attrs = {
        "srcs": attr.label_list(allow_files = True),
        "_builder": attr.label(default = ":build.py", allow_single_file = True),
    },
)
