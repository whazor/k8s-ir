Guides | box

# Running Pods

Use the sample Nix image to run a single command, or switch to the OCI catalog for multiple containers and image-specific arguments.

## Prepare a Nix image

From the repository root, build a standalone server and create a private bundle. Keep this shell open for the following commands.

```bash
bazel build //:server //:kubectl
work="$(mktemp -d)"
image="$(bazel run //:prepare -- "$work/bundle")"
K8S_IR_BUNDLE="$work/bundle" bazel-bin/k8s-ir 18891 &
server_pid=$!
```

The API listens on loopback. Use a free port and a trusted machine. The single-image mode supports the prepared entry point and one container per Pod.

## Create the Pod

```bash
bazel-bin/dev/kubectl --server=http://127.0.0.1:18891 create --validate=false -f - <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: hello
spec:
  restartPolicy: Never
  containers:
    - name: hello
      image: $image
EOF
```

Watch for the Pod to reach Succeeded. The server writes the greeting to stderr.

```bash
bazel-bin/dev/kubectl --server=http://127.0.0.1:18891 get pods
```

Stop the sample server when finished.

```bash
kill "$server_pid"
```

## Use the OCI catalog

Prepare a new directory per cluster. The catalog requires rootless OverlayFS and a connected [network mode](networking.html).

```bash
work="$(mktemp -d)"
bazel run //tools/oci:prepare -- "$work/images"
K8S_IR_NETWORK=rootless K8S_IR_IMAGES="$work/images" bazel-bin/k8s-ir
```

The first stdout line gives the server URL. Use the exact image references from `$work/images/catalog.json`. Images must be staged before startup. The runtime does not pull missing tags.

## Container isolation

Each container gets a writable OverlayFS layer backed by a 128 MiB tmpfs. Siblings can share disk-backed `emptyDir` volumes. The server captures up to 4 MiB of combined stdout and stderr per container until Pod deletion.

```bash
bazel test //tests/catalog:siblings
```
