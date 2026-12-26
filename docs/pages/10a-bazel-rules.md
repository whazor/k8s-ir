Reference | layers

# Bazel rules

## k8s_test

Runs a Python or shell script against a fresh server by default. Set `parent` to restore a private copy of a [checkpoint](#k8s_checkpoint). Each test receives `KUBECONFIG`, `KUBECTL`, `K8S_IR_URL` and `K8S_IR_PID`.

```starlark
load("//build:state.bzl", "k8s_test")

k8s_test(name = "nodes", src = "nodes.py")

k8s_test(
    name = "read_message",
    parent = ":app",
    src = "check.py",
    data = ["pod.yaml"],
    args = ["hello"],
)
```

For a fresh server, choose `local_images`, `snapshot`, `images` with `layers`, or `nix_image` to run Pods. With `parent`, declare images and volumes on the checkpoint. Both modes accept `users` to enable TLS and select the first identity for the kubeconfig. Only fresh servers accept `env` and `tls` directly.

## k8s_ir_process_test

Passes the server executable as the Python script’s first argument. The script starts and stops the server itself, so it can test startup errors or restarts.

```starlark
load("//build:k8s_ir.bzl", "k8s_ir_process_test")

k8s_ir_process_test(name = "restart", src = "restart.py")
```

## k8s_image

Selects one image from a prepared catalog. Use the exact registry, repository and tag from `catalog.json`. Set `uid` to run volume recipes as a specific user.

```starlark
load("//build:state.bzl", "k8s_image")

k8s_image(
    name = "busybox",
    ref = "registry.k8s.io/e2e-test-images/busybox:1.37.0-1",
    snapshot = "@conformance_images",
)
```

## k8s_local_image

Build a store from a Linux OCI config and ordered layers for the host architecture. Use a numeric image user. Supply layers from base to application as tar, gzip or Zstandard. Each test restores a private writable store. Image references must be unique.

```starlark
load("//build:state.bzl", "k8s_local_image", "k8s_test")

k8s_local_image(
    name = "app",
    ref = "local/app:dev",
    config = ":config.json",
    layers = [":base.tar.gz", ":app.tar.zst"],
)

k8s_test(name = "app_test", src = "check.py", local_images = [":app"])
```

## k8s_gateway

Compile v1 HTTPRoute files for a single Gateway namespace, name and section. Each rule selects one same-namespace Service port. Use exact hostnames and Exact or PathPrefix matches. The compiler rejects ambiguous matches, filters and cross-namespace backends.

```starlark
load("//build:gateway.bzl", "k8s_gateway")

k8s_gateway(
    name = "routes",
    srcs = ["routes.yaml"],
    listener = "default/dev/https",
    upstream_tls = {"default/web:443": "web.default.svc"},
)
```

Set `K8S_IR_GATEWAY_ROUTES` to the generated `routes.json` and provide [listener credentials](configuration.html#https-gateway). Only backends listed in `upstream_tls` use TLS. Rebuild the table and restart the server after changing routes.

## k8s_native_image

Builds a Pod image from a trusted Linux executable and its shared libraries. Each key in `files` is an absolute destination inside the image. Each value selects one Bazel file.

```starlark
load("//build:state.bzl", "k8s_native_image")

k8s_native_image(
    name = "web",
    ref = "demo/web:1",
    entrypoint = ":server",
    files = {"/srv/index.html": "index.html"},
)
```

## k8s_volume

Creates an empty volume. With `parent`, it reuses the layers of an existing volume or completed `k8s_run` without copying them.

```starlark
load("//build:state.bzl", "k8s_volume")

k8s_volume(name = "empty")
```

## k8s_run

Runs a Pod and saves its changes as reusable volume layers. Match each claim in `volumes` to a path in `mounts`. Choose either a shell script in `src` or an argument list in `command`.

```starlark
load("//build:state.bzl", "k8s_run")

k8s_run(
    name = "seeded",
    image = ":busybox",
    volumes = {"data": ":empty"},
    mounts = {"data": "/data"},
    command = ["/bin/sh", "-ec", "echo hello > /data/message"],
)

k8s_run(name = "migrated", parent = ":seeded", src = "migrate.sh")
```

A child inherits the image, volumes and mounts. Files in `data` appear under `/tmp/inputs`. Set `worker = True` to reuse Bazel workers or `block_cow = True` for block-level copy-on-write through FUSE.

## k8s_checkpoint

Captures API state with CRIU. The server creates `manifests` in order, then runs `setup` and `ready`. A child that only adds images or volumes reuses its parent’s API snapshot.

```starlark
load("//build:state.bzl", "k8s_checkpoint")

k8s_checkpoint(name = "base", manifests = ["namespace.yaml"])

k8s_checkpoint(
    name = "app",
    parent = ":base",
    images = [":web"],
    volumes = {"demo/data": ":migrated"},
)
```

Volume keys use `namespace/claim`. A bare claim name selects the `default` namespace. The workload must create or reference a matching PersistentVolumeClaim.

## k8s_browser_test

Restores the checkpoint, creates the workloads and waits for a ready Service endpoint. Playwright uses the Service as its base URL. The Service needs a ClusterIP and one HTTP port.

```starlark
load("//build:browser.bzl", "k8s_browser_test")

k8s_browser_test(
    name = "browser",
    parent = ":app",
    manifests = ["web.yaml"],
    namespace = "demo",
    service = "web",
    src = "web.spec.cjs",
)
```

## k8s_volume_operation

Runs a shell recipe using a raw OCI image index and its layers. Here `image` is an exact image reference. Each claim name selects an output group containing its saved layers.

```starlark
load("//build:k8s_ir.bzl", "k8s_volume_operation")

k8s_volume_operation(
    name = "archive",
    image = "registry.k8s.io/e2e-test-images/busybox:1.37.0-1",
    images = "@e2e_images//:images.json",
    layers = "@e2e_images//:layers",
    volumes = {"data": ":empty"},
    mounts = {"data": "/data"},
    src = "seed.sh",
)
```

## k8s_volume_test

Mounts saved volumes in a disposable Pod and runs a shell check. Writes made by the check are discarded.

```starlark
load("//build:k8s_ir.bzl", "k8s_volume_test")

k8s_volume_test(
    name = "check_archive",
    image = "registry.k8s.io/e2e-test-images/busybox:1.37.0-1",
    snapshot = "@conformance_images",
    volumes = {"data": ":archive"},
    mounts = {"data": "/data"},
    src = "check.sh",
)
```

## k8s_memory_snapshot

Runs `setup` on a fresh API server or a restored `parent`. Saves the server’s memory and `/state` in a CRIU archive.

```starlark
load("//build:memory.bzl", "k8s_memory_snapshot")

k8s_memory_snapshot(name = "api", setup = "seed.sh")
```

## k8s_memory_test

Restores a `k8s_memory_snapshot` archive in a private container and runs the test script.

```starlark
load("//build:memory.bzl", "k8s_memory_test")

k8s_memory_test(name = "check_api", snapshot = ":api", src = "check_api.py")
```
