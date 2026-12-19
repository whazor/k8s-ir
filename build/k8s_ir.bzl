"""Bazel integration tests against a private, disposable k8s-ir server."""

load("@rules_shell//shell:sh_test.bzl", "sh_test")
load("@tools//:paths.bzl", "OPENSSL", "PYTHON", "TEST_PATH")

def k8s_ir_test(
        name,
        src,
        images = None,
        layers = None,
        volumes = {},
        snapshot = None,
        nix_image = None,
        tls = False,
        users = [],
        data = [],
        args = [],
        env = {},
        tags = [],
        **kwargs):
    """Run a script against a fresh server with KUBECONFIG, KUBECTL and K8S_IR_PID.

    Choose a raw OCI catalog (images and layers), a prepared image_snapshot
    repository, or a realized Nix image. Volumes map namespace/claim to a
    snapshot target. Users get fresh bearer tokens over TLS, first user active.
    """
    if bool(images) != bool(layers):
        fail("images and layers must be supplied together")
    if len([v for v in [images, snapshot, nix_image] if v]) > 1:
        fail("select only one image source")
    if volumes and not (images or snapshot):
        fail("restoring volumes requires an image catalog")
    if len(users) != len(depset(users).to_list()):
        fail("test identities must be unique")

    inputs = [Label("//build:cluster.py"), Label("//:server"), Label("@kubectl//file"), src]
    settings = dict({"PATH": TEST_PATH}, **env)
    if images:
        inputs += [Label("//tools/oci:prepare.py"), images]
        data = data + [layers]
    if snapshot:
        # Keep the layer digests and extractor in the action key. The server
        # only ever writes through the test's private OverlayFS mount.
        catalog = snapshot + "//:store/catalog.json"
        data = data + [catalog, snapshot + "//:inputs.json"]
        settings["K8S_IR_SNAPSHOT"] = "$(location %s)" % catalog
    if volumes:
        settings["K8S_IR_VOLUMES"] = json.encode({claim: "$(locations %s)" % seed for claim, seed in volumes.items()})
        data = data + [Label("//build:volume.py"), Label("//build:overlay.py")] + depset(volumes.values()).to_list()
    if nix_image:
        prepare = Label("//tools/nix:prepare.py")
        data = data + [prepare, nix_image]
        settings["K8S_IR_NIX_IMAGE"] = "$(location %s)" % nix_image
        settings["K8S_IR_NIX_PREPARE"] = "$(location %s)" % prepare
    if tls or users:
        settings["K8S_IR_OPENSSL"] = OPENSSL + "/bin/openssl"
        settings["K8S_IR_USERS"] = json.encode(users)
    sh_test(
        name = name,
        srcs = [Label("//build:cluster.sh")],
        args = [PYTHON + "/bin/python3"] + ["$(location %s)" % f for f in inputs] + ["--"] + args,
        data = inputs + data,
        env = settings,
        tags = ["no-remote-exec", "no-sandbox"] + tags,
        **kwargs
    )

def k8s_ir_process_test(name, src, data = [], args = [], env = {}, tags = [], **kwargs):
    """For tests that need to launch and stop the server themselves."""
    sh_test(
        name = name,
        srcs = [Label("//build:cluster.sh")],
        args = [PYTHON + "/bin/python3", "$(location %s)" % src, "$(location //:server)"] + args,
        data = [src, Label("//:server"), Label("//build:cluster.py")] + data,
        env = dict({"PATH": TEST_PATH, "PYTHONPATH": "build"}, **env),
        tags = ["no-remote-exec", "no-sandbox"] + tags,
        **kwargs
    )

def _volume_impl(ctx):
    outputs = [ctx.actions.declare_file(ctx.label.name + "." + name + ".tar.gz") for name in ctx.attr.names]
    inputs = [ctx.file._volume, ctx.file._overlay]
    groups = {name: depset([output]) for name, output in zip(ctx.attr.names, outputs)}
    args = [PYTHON + "/bin/python3", "-B", ctx.file._volume.path]
    if ctx.file.src:
        runner = [ctx.file._server, ctx.file._kubectl, ctx.file._operation, ctx.file._prepare, ctx.file.images]
        inputs += runner + [ctx.file.src, ctx.file._cluster] + ctx.files.layers
        seeds = {}
        for name, dep in ctx.attr.seeds.items():
            parent = dep[DefaultInfo].files
            inputs += parent.to_list()
            seeds["default/" + name] = [seed.path for seed in parent.to_list()]
            groups[name] = depset(transitive = [parent, groups[name]])
        args.append(json.encode({
            "runner": [f.path for f in runner],
            "image": ctx.attr.image,
            "seeds": seeds,
            "outputs": {"default/" + name: f.path for name, f in zip(ctx.attr.names, outputs)},
            "pod": {"image": ctx.attr.image, "mounts": ctx.attr.mounts, "src": ctx.file.src.path, "uid": ctx.attr.uid},
        }))
    else:
        args += ["empty", outputs[0].path]
    ctx.actions.run(
        executable = args[0],
        arguments = args[1:],
        inputs = depset(inputs),
        outputs = outputs,
        env = {"PATH": TEST_PATH},
        execution_requirements = {"no-remote-exec": "1"},
        mnemonic = "K8sVolume",
        progress_message = "Building volume snapshot %{label}",
    )
    return [DefaultInfo(files = depset(transitive = groups.values())), OutputGroupInfo(**groups)]

_volume = rule(
    implementation = _volume_impl,
    attrs = {
        "names": attr.string_list(mandatory = True),
        "seeds": attr.string_keyed_label_dict(allow_files = True),
        "mounts": attr.string_dict(),
        "image": attr.string(),
        "uid": attr.int(),
        "src": attr.label(allow_single_file = True),
        "images": attr.label(allow_single_file = True),
        "layers": attr.label(allow_files = True),
        "_overlay": attr.label(default = "//build:overlay.py", allow_single_file = True),
        "_volume": attr.label(default = "//build:volume.py", allow_single_file = True),
        "_operation": attr.label(default = "//build:operation.py", allow_single_file = True),
        "_cluster": attr.label(default = "//build:cluster.py", allow_single_file = True),
        "_prepare": attr.label(default = "//tools/oci:prepare.py", allow_single_file = True),
        "_server": attr.label(default = "//:server", allow_single_file = True),
        "_kubectl": attr.label(default = "@kubectl//file", allow_single_file = True),
    },
)

def k8s_volume(name, **kwargs):
    """Produce an empty filesystem snapshot."""
    _volume(name = name, names = ["empty"], **kwargs)

def k8s_volume_operation(name, volumes, mounts, image, images, layers, src, uid = 0, **kwargs):
    """Run a shell recipe in one Pod. Each claim name selects an output group."""
    if not volumes or sorted(volumes) != sorted(mounts):
        fail("volumes and mounts must have the same nonempty set of claim names")
    _volume(
        name = name,
        names = volumes.keys(),
        seeds = volumes,
        mounts = mounts,
        image = image,
        images = images,
        layers = layers,
        src = src,
        uid = uid,
        **kwargs
    )


def k8s_volume_test(name, volumes, mounts, image, images = None, layers = None, src = None, uid = 0, **kwargs):
    """Check restored snapshots with a disposable Pod, discarding changes."""
    if not src:
        fail("a check script is required")
    if not volumes or sorted(volumes) != sorted(mounts):
        fail("volumes and mounts must have the same nonempty set of claim names")
    k8s_ir_test(
        name = name,
        src = Label("//build:operation.py"),
        images = images,
        layers = layers,
        volumes = {"default/" + key: seed for key, seed in volumes.items()},
        env = {
            "K8S_IR_ONLY_IMAGE": image,
            "K8S_IR_CHECK": json.encode({
                "src": "$(location %s)" % src,
                "mounts": mounts,
                "uid": uid,
                "image": image,
            }),
        },
        data = [src],
        **kwargs
    )
