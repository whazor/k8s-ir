# Browser demo

Run `bazel run //website:serve -- 8000` and open
[Try k8s-ir](http://127.0.0.1:8000/try.html) in Chromium. The static build
(`bazel build //website`) is in `bazel-bin/website/site`. Serve it from
localhost or HTTPS with JavaScript and WebAssembly MIME types. No backend
or external network bridge is needed. The article loads without the guest.

The demo boots the [Unkernel](https://github.com/pithings/unkernel) base
image in a worker. Bazel retargets the linked server IR to ARM64 before
optimization and bundles the dynamic loader and libraries from Nix.
The guest build uses `llvm-extract` to replace the native launcher, networking
and architecture-specific open flags with `workloads.c`. The two bundled
programs run under separate user IDs in one Linux guest. They share its
filesystem and loopback network. There is no OCI isolation or image pull.
The remaining bindings originate on x86-64 Linux, so check platform constants
and struct layouts before enabling more of the native runtime.

## PostgreSQL and Market list

The page submits two Pods to the guest API. PostgreSQL 17 initializes a
fresh database on tmpfs. The Market list HTTP server connects with libpq.
Once both Pods are Ready, the page checks `/healthz` for a successful query
against the groceries table and loads the app into a sandboxed iframe.
The iframe uses a private message port to reach the guest app through
`vm.fetch`. The VM has no external network backend. Database connections
use trust authentication inside this disposable demo only.

Add an item, check it off, and inspect the row from the shell.

```sh
kubectl get pods
kubectl logs postgres
psql -c 'SELECT item, done FROM groceries ORDER BY id'
```

Reloading the page or pressing Restart discards the whole database.

## Shell and metrics

To smoke test a build, check that the local node reports arm64 and Ready.
Create the sample ConfigMap, read it, delete it and read again (404).
Restart to discard the VM. For a WASI check, choose a trusted Preview 1
command with a `_start` export. The guest launches it through kwwasi and
the browser runs it in a worker. Its output and exit status appear in the
same panel. This path is independent of Pod scheduling.

The shell is a guest BusyBox PTY connected to xterm.js. ARM64 kubectl
uses the guest loopback API via `/tmp/config`. Try `kubectl get ns` or
`kubectl create configmap example --from-literal=message=hello` followed
by `kubectl get cm example -o yaml`.

The graphs cover the last minute of the whole Linux guest, including
kubectl, the in-memory filesystem and the API server. CPU is the busy
fraction between successive /proc/stat samples, excluding idle and I/O
wait. Memory is MemTotal minus MemAvailable from /proc/meminfo.

## Deploy

From a clean checkout, build the static directory and send just the site and
its nginx configuration to the existing Dokku app.

```sh
bazel build //website
tar --mode=u+rwX -cf - -C "$PWD/website/dokku" Dockerfile default.conf -C "$PWD/bazel-bin/website" site | dokku git:from-archive k8s-ir --
```
