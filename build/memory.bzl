"""Rootless CRIU fixtures for local Bazel integration tests."""

load("@rules_shell//shell:sh_test.bzl", "sh_test")
load("@tools//:paths.bzl", "BUSYBOX", "CRIU", "CRUN", "IP", "OPENSSL", "PYTHON", "TEST_PATH")

_PATH = TEST_PATH + ":" + ":".join([tool + "/bin" for tool in [CRUN, CRIU, IP, BUSYBOX]])
_RUNNER = Label("//build:memory.py")
_SERVER = Label("//:server")
_KUBECTL = Label("@kubectl//file")

def _snapshot_impl(ctx):
    output = ctx.actions.declare_file(ctx.label.name + ".tar.gz")
    inputs = [ctx.file._runner, ctx.file._server, ctx.file._kubectl, ctx.file.setup]
    args = ctx.actions.args()
    args.add("-B")
    args.add_all(inputs)
    args.add(ctx.file.parent or "-")
    args.add(output)
    resources = ctx.files.manifests + ctx.files.steps + ctx.files.data
    args.add_all(resources)
    args.add("--")
    if ctx.attr.recipe:
        args.add(json.encode({
            "manifests": ["/data/" + f.basename for f in ctx.files.manifests],
            "steps": ["/data/" + f.basename for f in ctx.files.steps],
        }))
    args.add_all(ctx.attr.args)
    ctx.actions.run(
        executable = PYTHON + "/bin/python3",
        arguments = [args],
        inputs = inputs + ctx.files.parent + resources,
        outputs = [output],
        env = {"PATH": _PATH},
        execution_requirements = {"local": "1", "no-remote": "1"},
        mnemonic = "K8sCheckpoint",
        progress_message = "Checkpointing k8s-ir %{label}",
    )
    return [DefaultInfo(files = depset([output]))]

k8s_memory_snapshot = rule(
    doc = "Run setup on a fresh or restored API server and save its memory and /state.",
    implementation = _snapshot_impl,
    attrs = {
        "setup": attr.label(allow_single_file = True, mandatory = True),
        "parent": attr.label(allow_single_file = True),
        "data": attr.label_list(allow_files = True),
        "recipe": attr.bool(),
        "manifests": attr.label_list(allow_files = True),
        "steps": attr.label_list(allow_files = True),
        "args": attr.string_list(),
        "_runner": attr.label(default = _RUNNER, allow_single_file = True),
        "_server": attr.label(default = _SERVER, allow_single_file = True),
        "_kubectl": attr.label(default = _KUBECTL, allow_single_file = True),
    },
)

def k8s_memory_test(name, snapshot, src, data = [], args = [], tags = [], branch = None, users = [], block_cow = False, **kwargs):
    """Run a Python or shell test in its own restored container."""
    inputs = [_RUNNER, _SERVER, _KUBECTL, src, snapshot]
    env = {"PATH": _PATH}
    extra = []
    if branch:
        native.filegroup(name = name + "_plan", srcs = [branch], output_group = "plan", tags = ["manual"])
        extra = [branch, ":" + name + "_plan", Label("//build:volume.py"), Label("//build:overlay.py")]
        env["K8S_IR_BRANCH"] = "$(location :%s_plan)" % name
        if block_cow:
            extra.append(Label("//pkg/cow:cow"))
            env["K8S_IR_COW"] = "$(location //pkg/cow:cow)"
    if users:
        extra.append(Label("//build:cluster.py"))
        env.update({"K8S_IR_USERS": json.encode(users), "K8S_IR_OPENSSL": OPENSSL + "/bin/openssl"})
    sh_test(
        name = name,
        srcs = [Label("//build:cluster.sh")],
        data = inputs + data + extra,
        args = [PYTHON + "/bin/python3"] + ["$(location %s)" % f for f in inputs] +
               ["-"] + ["$(locations %s)" % f for f in data] + ["--"] + args,
        env = env,
        tags = ["manual", "local", "no-remote"] + tags,
        **kwargs
    )
