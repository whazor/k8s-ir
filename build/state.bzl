"""Compose independently cached OCI images, volume recipes and API checkpoints."""
load("@tools//:paths.bzl", "GLIBC_BIN", "PYTHON", "TEST_PATH")
load("//build:k8s_ir.bzl", _run = "k8s_run", _test = "k8s_test", _volume = "k8s_volume")
load("//build:memory.bzl", "k8s_memory_snapshot")
load("//build:state_info.bzl", "ImageInfo", "StateInfo", "merge_volumes")

k8s_volume = _volume
k8s_run = _run
k8s_test = _test

def _image_impl(ctx):
    return [ImageInfo(ref = ctx.attr.ref, catalog = ctx.file.catalog, inputs = [ctx.file.catalog, ctx.file.inputs], uid = ctx.attr.uid)]

_image = rule(
    implementation = _image_impl,
    attrs = {
        "ref": attr.string(mandatory = True),
        "uid": attr.int(),
        "catalog": attr.label(allow_single_file = True),
        "inputs": attr.label(allow_single_file = True),
    },
)

def k8s_image(name, ref, snapshot, **kwargs):
    """Select a pinned reference from an image_snapshot repository."""
    _image(name = name, ref = ref, catalog = snapshot + "//:store/catalog.json",
           inputs = snapshot + "//:inputs.json", **kwargs)

def _compose(ctx):
    parent = ctx.attr.parent[StateInfo] if ctx.attr.parent else None
    volumes = merge_volumes(parent, ctx.attr.volumes)
    images = dict(parent.images) if parent else {}
    for target in ctx.attr.images + ctx.attr.volumes.values():
        if ImageInfo in target:
            image = target[ImageInfo]
            images[image.ref] = image
        elif StateInfo in target:
            images.update(target[StateInfo].images)
    if volumes and not images:
        fail("Volumes require at least one prepared image")
    claims = {}
    for key, group in volumes.items():
        claim = key if "/" in key else "default/" + key
        if claim in claims or len(claim.split("/")) != 2 or not all(claim.split("/")):
            fail("Invalid or duplicate namespace/claim: " + claim)
        claims[claim] = [f.short_path for f in group.to_list()]
    memory = ctx.file.memory or (parent.memory if parent else None)
    if not memory:
        fail("k8s_checkpoint requires API state")
    files = [memory]
    for image in images.values():
        files.extend(image.inputs)
    config = ctx.actions.declare_file(ctx.label.name + ".json")
    ctx.actions.write(config, json.encode({
        "images": {ref: image.catalog.short_path for ref, image in images.items()},
        "volumes": claims,
    }))
    deps = depset(files, transitive = volumes.values())
    return [
        StateInfo(local_only = True, memory = memory, volumes = volumes, images = images, image = None, mounts = {}),
        DefaultInfo(files = depset([config], transitive = [deps])),
        OutputGroupInfo(memory = depset([memory]), plan = depset([config])),
    ]

_state = rule(
    implementation = _compose,
    attrs = {
        "memory": attr.label(allow_single_file = True),
        "parent": attr.label(providers = [StateInfo]),
        "images": attr.label_list(providers = [ImageInfo]),
        "volumes": attr.string_keyed_label_dict(allow_files = True),
    },
)

def k8s_checkpoint(name, parent = None, manifests = [], setup = None, ready = None,
                   images = [], volumes = {}, data = [], args = [], tags = [], **kwargs):
    """Capture API state independently from image and volume dependencies."""
    steps = [step for step in [setup, ready] if step]
    memory = None
    if not parent or steps or manifests:
        previous = None
        if parent:
            native.filegroup(name = name + "_previous", srcs = [parent], output_group = "memory", tags = ["manual"])
            previous = ":" + name + "_previous"
        k8s_memory_snapshot(
            name = name + "_api",
            parent = previous,
            setup = Label("//build:recipe.py"),
            recipe = True,
            manifests = manifests,
            steps = steps,
            data = data,
            args = args,
            tags = ["manual"],
        )
        memory = ":" + name + "_api"
    _state(name = name, parent = parent, memory = memory, images = images, volumes = volumes, tags = tags, **kwargs)

def _native_image(ctx):
    store = ctx.actions.declare_directory(ctx.label.name + ".store")
    files = {}
    for dest, target in ctx.attr.files.items():
        if not dest.startswith("/") or any([p in ["", ".", ".."] for p in dest[1:].split("/")]):
            fail("Expected an absolute image path: " + dest)
        srcs = target.files.to_list()
        if len(srcs) != 1:
            fail("Expected one file for " + dest)
        files[dest] = srcs[0]

    ctx.actions.run(
        executable = PYTHON + "/bin/python3",
        arguments = ["-B", ctx.file._builder.path, store.path, ctx.attr.ref, GLIBC_BIN + "/bin/ldd",
                     ctx.file.entrypoint.path, json.encode({dest: src.path for dest, src in files.items()})],
        inputs = [ctx.file._builder, ctx.file._prepare, ctx.file.entrypoint] + files.values(),
        outputs = [store],
        env = {"PATH": TEST_PATH},
        execution_requirements = {"no-remote": "1"},
        mnemonic = "NativePodImage",
    )
    catalog = struct(path = store.path + "/catalog.json", short_path = store.short_path + "/catalog.json")
    return [
        DefaultInfo(files = depset([store])),
        ImageInfo(ref = ctx.attr.ref, catalog = catalog, inputs = [store], uid = 0),
    ]

k8s_native_image = rule(
    implementation = _native_image,
    doc = "Build a local Pod image from a Linux executable and files at absolute paths.",
    attrs = {
        "ref": attr.string(mandatory = True),
        "entrypoint": attr.label(allow_single_file = True, mandatory = True),
        "files": attr.string_keyed_label_dict(allow_files = True),
        "_builder": attr.label(default = "//tools/oci:native.py", allow_single_file = True),
        "_prepare": attr.label(default = "//tools/oci:prepare.py", allow_single_file = True),
    },
)


def _local_store(ctx, config, layers):
    store = ctx.actions.declare_directory(ctx.label.name + ".store")
    ctx.actions.run(
        executable = PYTHON + "/bin/python3",
        arguments = ["-B", ctx.file._builder.path, store.path, ctx.attr.ref, config.path] + [f.path for f in layers],
        inputs = [ctx.file._builder, ctx.file._prepare, config] + layers,
        outputs = [store],
        env = {"PATH": TEST_PATH},
        execution_requirements = {"no-remote": "1"},
        mnemonic = "LocalPodImage",
    )
    catalog = struct(path = store.path + "/catalog.json", short_path = store.short_path + "/catalog.json")
    return [
        DefaultInfo(files = depset([store])),
        ImageInfo(ref = ctx.attr.ref, catalog = catalog, inputs = [store], uid = ctx.attr.uid),
    ]

_LOCAL_ATTRS = {
    "ref": attr.string(mandatory = True),
    "uid": attr.int(),
    "_builder": attr.label(default = "//tools/oci:local.py", allow_single_file = True),
    "_prepare": attr.label(default = "//tools/oci:prepare.py", allow_single_file = True),
}

def _local_image(ctx):
    return _local_store(ctx, ctx.file.config, ctx.files.layers)

k8s_local_image = rule(
    implementation = _local_image,
    doc = "Import a Linux OCI config and ordered layer blobs from local Bazel targets.",
    attrs = dict(_LOCAL_ATTRS, config = attr.label(allow_single_file = True, mandatory = True),
                 layers = attr.label_list(allow_files = True, mandatory = True)),
)

def rules_img_adapter(manifest_provider):
    """Pass rules_img's ImageManifestInfo here to avoid a dependency for other users."""
    def _import(ctx):
        manifest = ctx.attr.image[manifest_provider]
        layers = [layer.blob for layer in manifest.layers]
        if None in layers:
            fail("Build a complete image with local layer blobs. Shallow and compact-only layers are unsupported.")
        return _local_store(ctx, manifest.config, layers)

    return rule(
        implementation = _import,
        attrs = dict(_LOCAL_ATTRS, image = attr.label(providers = [manifest_provider], mandatory = True)),
    )
