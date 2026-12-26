Guides | box

# Running Pods

The [development cluster](quickstart.html) starts with an offline OCI catalog. To run a one-shot Pod there, use the pinned BusyBox image.

```bash
kubectl run hello --restart=Never --image=registry.k8s.io/e2e-test-images/busybox:1.37.0-1 --command -- /bin/busybox echo hello
kubectl wait --for=jsonpath='{.status.phase}'=Succeeded pod/hello --timeout=30s
kubectl logs hello
kubectl delete pod hello
```

For a separate cluster, choose a Nix bundle, the [OCI catalog](#use-the-oci-catalog) or a [local Bazel image](bazel-rules.html#k8s_local_image).

## Prepare a Nix image

After [building the token helper](networking.html#delegate-pod-networking), build a standalone server and create a private bundle. Keep this shell open for the following commands.

```bash
bazel build //:server //:kubectl
work="$(mktemp -d)"
image="$(bazel run //:prepare -- "$work/bundle")"
K8S_IR_BUNDLE="$work/bundle" K8S_IR_UNIT=k8s-ir-hello.service dev/bpf-token/run bazel-bin/k8s-ir 18891 &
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
sudo systemctl stop k8s-ir-hello.service
```

## Use the OCI catalog

Prepare a new directory per cluster. The catalog requires OverlayFS and [eBPF delegation](networking.html).

```bash
work="$(mktemp -d)"
bazel run //tools/oci:prepare -- "$work/images"
K8S_IR_IMAGES="$work/images" dev/bpf-token/run bazel-bin/k8s-ir
```

The first stdout line gives the server URL. Use the exact image references from `$work/images/catalog.json`. Images must be staged before startup. The runtime does not pull missing tags.

## Container isolation

Each container gets a writable OverlayFS layer backed by a 128 MiB tmpfs. Siblings can share disk-backed `emptyDir` volumes. The server captures up to 4 MiB of combined stdout and stderr per container until Pod deletion.

```bash
bazel test //tests/catalog:siblings
```
