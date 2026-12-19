"""Fetch the Linux amd64 images used by the pinned Kubernetes e2e runner."""

def _catalog(ctx):
    images = {}
    downloaded = {}
    for reference, pin in ctx.attr.images.items():
        repo = reference.split(":")[0]
        url = "https://registry.k8s.io/v2/" + repo
        manifest = "manifests/" + pin
        ctx.download(url + "/manifests/sha256:" + pin, output = manifest, sha256 = pin)
        metadata = json.decode(ctx.read(manifest))
        parts = []
        for descriptor in [metadata["config"]] + metadata["layers"]:
            algo, digest = descriptor["digest"].split(":")
            if algo != "sha256":
                fail("unsupported OCI digest " + algo)
            path = "blobs/" + digest
            if digest not in downloaded:
                ctx.download(url + "/blobs/sha256:" + digest, output = path, sha256 = digest)
                downloaded[digest] = True
            parts.append(path)
        images["registry.k8s.io/" + reference] = dict(digest = pin, config = parts[0], layers = parts[1:])
    ctx.file("images.json", json.encode(images))
    ctx.file("BUILD.bazel", """
exports_files(["images.json"])
filegroup(name = "layers", srcs = glob(["blobs/*"]), visibility = ["//visibility:public"])
""")

oci_catalog = repository_rule(implementation = _catalog, attrs = {"images": attr.string_dict(mandatory = True)})
