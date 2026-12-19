"""Stage pinned public GHCR artifacts in Bazel's repository cache."""

def _registry(ctx):
    catalog = {}
    fetched = {}
    for ref, pin in ctx.attr.images.items():
        path = ref.split("@")[0].split(":")[0].removeprefix("ghcr.io/")
        if not ref.startswith("ghcr.io/"):
            fail("expected ghcr.io/ image")
        token_url = "https://ghcr.io/token?service=ghcr.io&scope=repository:" + path + ":pull"
        ctx.download(token_url, output = "token.json")
        token = json.decode(ctx.read("token.json"))["token"]
        ctx.delete("token.json")
        headers = {"Authorization": "Bearer " + token, "Accept": "application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"}
        base = "https://ghcr.io/v2/" + path + "/"
        manifest = "manifests/" + pin
        ctx.download(base + "manifests/sha256:" + pin, output = manifest, sha256 = pin, headers = headers)
        doc = json.decode(ctx.read(manifest))
        parts = []
        for obj in [doc["config"]] + doc["layers"]:
            digest = obj["digest"].removeprefix("sha256:")
            local = "blobs/" + digest
            if digest not in fetched:
                ctx.download(base + "blobs/sha256:" + digest, output = local, sha256 = digest, headers = headers)
                fetched[digest] = True
            parts.append(local)
        if doc["config"]["mediaType"] == "application/vnd.cncf.helm.config.v1+json":
            ctx.symlink(manifest, "chart/manifest.json")
            for part in parts:
                ctx.symlink(part, "chart/" + part.split("/")[-1])
        else:
            catalog[ref] = dict(digest = pin, config = parts[0], layers = parts[1:])

    for name, digest in ctx.attr.binaries.items():
        path = ctx.attr.binary_registry + "/" + name
        ctx.download("https://ghcr.io/token?service=ghcr.io&scope=repository:" + path + ":pull", output = "token.json")
        token = json.decode(ctx.read("token.json"))["token"]
        ctx.delete("token.json")
        layer = name + ".tar.gz"
        ctx.download("https://ghcr.io/v2/" + path + "/blobs/sha256:" + digest, output = layer,
                     sha256 = digest, headers = {"Authorization": "Bearer " + token})
        ctx.extract(layer, output = "bin", stripPrefix = ctx.attr.binary_prefix)
        ctx.delete(layer)
    ctx.file("images.json", json.encode(catalog))
    ctx.file("BUILD.bazel", """
exports_files(["images.json"] + glob(["chart/manifest.json", "bin/*"], allow_empty = True))
filegroup(name = "layers", srcs = glob(["blobs/*"], allow_empty = True), visibility = ["//visibility:public"])
filegroup(name = "controllers", srcs = glob(["bin/*"], allow_empty = True) + glob(["chart/*"], allow_empty = True), visibility = ["//visibility:public"])
""")

registry_assets = repository_rule(
    implementation = _registry,
    attrs = {
        "images": attr.string_dict(),
        "binaries": attr.string_dict(),
        "binary_registry": attr.string(default = "fluxcd"),
        "binary_prefix": attr.string(default = "usr/local/bin"),
    },
)
