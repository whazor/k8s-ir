"""Bazel integration tests against a private, disposable k8s-ir server."""

load("@rules_shell//shell:sh_test.bzl", "sh_test")
load("@tools//:paths.bzl", "CRIU", "OPENSSL", "PYTHON", "TEST_PATH")
load("//build:memory.bzl", "k8s_memory_test")
load("//build:state_info.bzl", "ImageInfo", "StateInfo", "merge_volumes")

def k8s_test(
        name,
        parent = None,
        src = None,
        data = [],
        images = None,
        layers = None,
        volumes = {},
        block_cow = False,
        snapshot = None,
        local_images = [],
        nix_image = None,
        tls = False,
        users = [],
        args = [],
        env = {},
        tags = [],
        **kwargs):
    """Run src against a fresh server or a private restore of parent.

    Fresh tests can select an OCI catalog (images and layers), a prepared
    snapshot repository, local Bazel images or a Nix image. Restored tests inherit image roots
    and PVCs from their k8s_checkpoint. The first user is active in KUBECONFIG.
    """
    if not src:
        fail("k8s_test requires a script in src")
    if len(users) != len(depset(users).to_list()):
        fail("test identities must be unique")
    if parent != None:
        if images or layers or local_images or snapshot or nix_image or volumes:
            fail("With parent, declare images and volumes on k8s_checkpoint")
        if env or tls:
            fail("env and tls are only supported on fresh servers. Use users for authenticated restores")
        native.filegroup(name = name + "_memory", srcs = [parent], output_group = "memory", tags = ["manual"])
        k8s_memory_test(
            name = name,
            snapshot = ":" + name + "_memory",
            branch = parent,
            src = src,
            users = users,
            block_cow = block_cow,
            data = data,
            args = args,
            tags = tags,
            **kwargs
        )
        return

    if bool(images) != bool(layers):
        fail("images and layers must be supplied together")
    if len([v for v in [images, snapshot, local_images, nix_image] if v]) > 1:
        fail("select only one image source")
    if volumes and not (images or snapshot or local_images):
        fail("restoring volumes requires an image catalog")
    inputs = [Label("//build:cluster.py"), Label("//:server"), Label("@kubectl//file"), src]
    settings = dict({"PATH": TEST_PATH}, **env)
    if images:
        inputs += [Label("//tools/oci:prepare.py"), images]
        data = data + [layers]
    if local_images:
        data = data + local_images
        settings["K8S_IR_LOCAL_IMAGES"] = json.encode(["$(location %s)" % image for image in local_images])
    if snapshot:
        # Keep the layer digests and extractor in the action key. The server
        # only ever writes through the test's private OverlayFS mount.
        catalog = snapshot + "//:store/catalog.json"
        data = data + [catalog, snapshot + "//:inputs.json"]
        settings["K8S_IR_SNAPSHOT"] = "$(location %s)" % catalog
    if block_cow and not volumes:
        fail("block_cow needs a restored volume")
    if volumes:
        settings["K8S_IR_VOLUMES"] = json.encode({claim: "$(locations %s)" % seed for claim, seed in volumes.items()})
        data = data + [Label("//build:volume.py"), Label("//build:overlay.py")] + depset(volumes.values()).to_list()
        if block_cow:
            data = data + [Label("//pkg/cow:cow")]
            settings["K8S_IR_COW"] = "$(location //pkg/cow:cow)"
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
    base = ctx.attr.parent[StateInfo] if ctx.attr.parent else None
    if base and not (ctx.file.src or ctx.attr.command):
        if base.memory or not base.volumes:
            fail("k8s_volume needs a volume or a k8s_run as its parent")
        # A new claim gets its own upper at mount time. There is no layer
        # to materialize until a recipe writes to it.
        return [
            DefaultInfo(files = depset(transitive = base.volumes.values())),
            OutputGroupInfo(**base.volumes),
            base,
        ]
    volumes = merge_volumes(base, ctx.attr.seeds)
    mounts = dict(base.mounts) if base else {}
    mounts.update(ctx.attr.mounts)
    names = volumes.keys() or ["empty"]
    image = ctx.attr.prepared[ImageInfo] if ctx.attr.prepared else (base.image if base else None)
    local_only = bool(ctx.attr.process) or (base and base.local_only) or any([
        target[StateInfo].local_only for target in ctx.attr.seeds.values() if StateInfo in target
    ])
    inputs = [ctx.file._volume, ctx.file._overlay]
    if ctx.attr.process:
        if not image or image.uid != 0 or "/checkpoint" not in mounts.values():
            fail("Process snapshots need a prepared UID 0 image and a /checkpoint volume")
        inputs.append(ctx.file._process)
    outputs = [ctx.actions.declare_file(ctx.label.name + "." + name + ".tar.gz") for name in names]
    groups = {name: depset([output]) for name, output in zip(names, outputs)}
    args = [PYTHON + "/bin/python3", "-B", ctx.file._volume.path]
    if ctx.file.src or ctx.attr.command:
        if not volumes or sorted(volumes) != sorted(mounts):
            fail("Each claim needs a mount and a volume")
        runner = [ctx.file._server, ctx.file._kubectl, ctx.file._operation]
        if image:
            inputs += image.inputs
        else:
            if not ctx.file.images:
                fail("k8s_run needs an explicit image or a parent k8s_run with an image")
            runner += [ctx.file._prepare, ctx.file.images]
        ref = image.ref if image else ctx.attr.image
        inputs += runner + [ctx.file._cluster] + ctx.files.src + ctx.files.layers + ctx.files.data
        seeds = {}
        for name, parent in volumes.items():
            inputs += parent.to_list()
            seeds["default/" + name] = [seed.path for seed in parent.to_list()]
            groups[name] = depset(transitive = [parent, groups[name]])
        recipe = json.encode({
            "runner": [f.path for f in runner],
            "image": ref,
            "process": ctx.attr.process,
            "snapshot": image.catalog.path if image else None,
            "seeds": seeds,
            "outputs": {"default/" + name: f.path for name, f in zip(names, outputs)},
            "pod": {
                "image": ref,
                "mounts": mounts,
                "src": ctx.file.src.path if ctx.file.src else None,
                "command": ([PYTHON + "/bin/python3", "-B", "/tmp/inputs/process.py",
                             CRIU + "/bin/criu", ctx.attr.process] if ctx.attr.process else []) + ctx.attr.command,
                "data": [f.path for f in ctx.files.data] + ([ctx.file._process.path] if ctx.attr.process else []),
                "uid": image.uid if image else ctx.attr.uid,
            },
        })
        args.append(recipe)
    else:
        args += ["empty", outputs[0].path]
    env = {"PATH": TEST_PATH}
    requirements = {"no-remote-exec": "1"}
    if local_only:
        # Keep process memory off remote executors and caches. The "local" tag
        # forces standalone execution, so set the worker restrictions separately.
        requirements = {"no-remote": "1"}
        if ctx.attr.worker:
            requirements["no-sandbox"] = "1"
            env["K8S_IR_UNPACK"] = "always"
        else:
            requirements["local"] = "1"
    if ctx.attr.block_cow:
        inputs.append(ctx.executable._cow)
        env["K8S_IR_COW"] = ctx.executable._cow.path
        # /dev/fuse must be visible inside the private mount namespace.
        requirements["no-sandbox"] = "1"
    arguments = args[1:]
    tools = []
    if ctx.attr.worker:
        if not (ctx.file.src or ctx.attr.command):
            fail("Persistent workers require a recipe")
        # Keep the startup command constant. Each fixture and its declared
        # outputs travel in a separate WorkRequest.
        params = ctx.actions.args()
        params.add(recipe)
        params.set_param_file_format("multiline")
        params.use_param_file("@%s", use_always = True)
        arguments = ["-B", ctx.file._worker.path, params]
        tools = [ctx.file._worker, ctx.file._volume, ctx.file._overlay, ctx.file._cluster]
        requirements.update({"supports-workers": "1", "requires-worker-protocol": "json"})
    # --run_under only wraps tests. Volume recipes are build actions.
    launcher = ctx.var.get("K8S_IR_BPF_LAUNCHER") if ctx.file.src or ctx.attr.command else None
    if launcher:
        requirements["no-sandbox"] = "1"
        arguments = [args[0]] + arguments
    ctx.actions.run(
        executable = launcher or args[0],
        arguments = arguments,
        tools = tools,
        inputs = depset(inputs),
        outputs = outputs,
        env = env,
        execution_requirements = requirements,
        mnemonic = "K8sFixture" if ctx.attr.worker else "K8sVolume",
        progress_message = "Building volume snapshot %{label}",
    )
    return [
        DefaultInfo(files = depset(transitive = groups.values())),
        OutputGroupInfo(**groups),
        StateInfo(local_only = local_only, memory = None, volumes = groups, mounts = mounts, image = image,
                  images = {image.ref: image} if image else {}),
    ]

_volume = rule(
    implementation = _volume_impl,
    attrs = {
        "parent": attr.label(providers = [StateInfo]),
        "block_cow": attr.bool(),
        "worker": attr.bool(),
        "_worker": attr.label(default = "//build:volume_worker.py", allow_single_file = True),
        "_cow": attr.label(default = "//pkg/cow:cow", executable = True, cfg = "exec"),
        "prepared": attr.label(providers = [ImageInfo]),
        "command": attr.string_list(),
        "process": attr.string(values = ["", "dump", "restore"]),
        "_process": attr.label(default = "//build:process.py", allow_single_file = True),
        "data": attr.label_list(allow_files = True),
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

def k8s_volume(name, parent = None, **kwargs):
    """Start empty or reuse a previous volume's immutable layers without copying."""
    if kwargs.get("block_cow"):
        fail("Set block_cow on the recipe or test that mounts the volume")
    _volume(name = name, parent = parent, **kwargs)

def k8s_run(name, image = None, parent = None, volumes = {}, mounts = {}, src = None, command = [], worker = False, **kwargs):
    """Run a Pod with inherited volumes, optionally using Bazel's K8sFixture worker pool."""
    if kwargs.get("process") and src:
        fail("Use command for process snapshots")
    if bool(src) == bool(command):
        fail("Choose exactly one script or command")
    if not image and not parent:
        fail("Supply an image or inherit one from a parent operation")
    _volume(name = name, prepared = image, parent = parent, seeds = volumes, mounts = mounts,
            src = src, command = command, worker = worker, **kwargs)

def k8s_volume_operation(name, volumes, mounts, image, images, layers, src, uid = 0, **kwargs):
    """Run a shell recipe in one Pod. Each claim name selects an output group."""
    if not volumes or sorted(volumes) != sorted(mounts):
        fail("volumes and mounts must have the same nonempty set of claim names")
    _volume(
        name = name,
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
    k8s_test(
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
