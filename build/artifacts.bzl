"""Pinned binaries and Pod images for the native Linux build."""

load("@bazel_tools//tools/build_defs/repo:http.bzl", "http_archive", "http_file")
load("//build:oci.bzl", "oci_catalog")

# Kubernetes v1.34.1 test/utils/image/manifest.go, pinned to platform manifests.
_IMAGES = {
    "e2e-test-images/agnhost:2.56": {
        "amd64": "30ffacb713aad721881f1c11a768df228bfad3dc366d268e82b02fc43511dfa4",
        "arm64": "91e747231962716d1784303e7f0fb2346c3580782bdbfef0fda1ce3c944dc7c5",
    },
    "e2e-test-images/busybox:1.37.0-1": {
        "amd64": "3d020796a9b403c8a1b6d6fff8ca58eb4c524e8bfad99d084538bbcbdb85bac9",
        "arm64": "4a63a2d816d3da5261bba619d6409f521713509cc61c9c0bf598cd612c559065",
    },
    "e2e-test-images/httpd:2.4.38-4": {
        "amd64": "21e720a020bf8d492b5dd2fe0f31a5205021176f505ecf35b10177f8bfd68980",
        "arm64": "75a4373e0c7550bd43af0b3d9611489fc068b04b5b5c5aad394297d30150ceb2",
    },
    "e2e-test-images/jessie-dnsutils:1.7": {
        "amd64": "f64f32aabd0d0eb2e8802bf5ab8508a649af07e26514ebb46253cde785055560",
        "arm64": "6bec93136cd4d23c3e56b1a2d5f155a9b760b932189c5f68fc728c4197a8d848",
    },
    "e2e-test-images/nginx:1.14-4": {
        "amd64": "c42b04e8cf71231fac5dbc833366f7ce2ae78ef8b9df4304fcb83edcd495f69f",
        "arm64": "737d9b3025311cbe1f1065e7f3974bf23cb4bb5e704cda91aeb92120e062f02f",
    },
    "pause:3.10.1": {
        "amd64": "e5b941ef8f71de54dc3a13398226c269ba217d06650a21bd3afcf9d890cf1f41",
        "arm64": "e9c466420bcaeede00f46ecfa0ca8cd854c549f2f13330e2723173d88f2de70f",
    },
}

def _artifacts(ctx):
    arch = {"aarch64": "arm64", "amd64": "amd64", "x86_64": "amd64"}[ctx.os.arch]
    http_file(
        name = "kubectl",
        urls = ["https://dl.k8s.io/release/v1.34.1/bin/linux/%s/kubectl" % arch],
        sha256 = {
            "amd64": "7721f265e18709862655affba5343e85e1980639395d5754473dafaadcaa69e3",
            "arm64": "420e6110e3ba7ee5a3927b5af868d18df17aae36b720529ffa4e9e945aa95450",
        }[arch],
        executable = True,
    )
    http_archive(
        name = "kubernetes_tests",
        urls = ["https://dl.k8s.io/release/v1.34.1/kubernetes-test-linux-%s.tar.gz" % arch],
        sha256 = {
            "amd64": "140b4046b44ca04ce7b46d3a6f1e24304509c171a83ebe965cc0bc77e3932538",
            "arm64": "f2ae229710ada8aca804cf4df4149582935c54983cc453144190095245485e43",
        }[arch],
        strip_prefix = "kubernetes/test/bin",
        build_file_content = 'exports_files(["e2e.test"])',
    )
    oci_catalog(
        name = "e2e_images",
        images = {ref: pins[arch] for ref, pins in _IMAGES.items()},
    )

    # Link the package against Noble's versioned Jansson ABI.
    mirror = "ports.ubuntu.com/ubuntu-ports" if arch == "arm64" else "archive.ubuntu.com/ubuntu"
    http_file(
        name = "deb_jansson",
        urls = ["https://%s/pool/main/j/jansson/libjansson4_2.14-2build2_%s.deb" % (mirror, arch)],
        sha256 = {
            "amd64": "0cf79113f5d193ce9af2be2ff4b2c3b30dd4e55a0b6c47f7d28f6c849ff3aa60",
            "arm64": "a9d513eae76f4efb1c7370413bd21634fcfc0955e103d26af95f298af6c90abd",
        }[arch],
    )
    return ctx.extension_metadata(reproducible = True)

native_artifacts = module_extension(implementation = _artifacts, arch_dependent = True)
