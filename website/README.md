# Browser demo

Run `bazel run //website:serve -- 8000` and open
[Try k8s-ir](http://127.0.0.1:8000/try.html) in Chromium. The static build
(`bazel build //website`) is in `bazel-bin/website/site`. Serve it from
localhost or HTTPS with JavaScript and WebAssembly MIME types and support
for HTTP byte ranges (206 Partial Content). The article loads without the guest.

The demo boots the [Unkernel](https://github.com/pithings/unkernel) base
image in a worker. Bazel retargets the linked server IR to ARM64 before
optimization and bundles the dynamic loader and libraries from Nix.
The kernel keeps its bundled initramfs. A second block device, `/dev/wdb`,
mounts the compressed SquashFS image read-only at `/opt/k8s`. Unkernel
fetches blocks over HTTP as the guest accesses the programs, libraries
and PostgreSQL resources. The image filename includes a content hash
so browsers can cache ranges across reloads. The PostgreSQL disk stays
on `/dev/wda`.

The guest build uses `llvm-extract` to replace the native launcher, networking
and architecture-specific open flags with `workloads.c`. The two bundled
programs run under separate user IDs in one Linux guest. They share its
filesystem and loopback network. There is no OCI isolation or image pull.
The remaining bindings originate on x86-64 Linux, so check platform constants
and struct layouts before enabling more of the native runtime.

## PostgreSQL and Market list

The guest runs two single-replica Deployments, `postgres` and `market`.
The page submits the claim and both Deployments directly to the guest API
so PostgreSQL can start before kubectl loads. The same resources are in
`/tmp/demo.json`. The shell lists the Pods, follows each rollout and lists
the Pods again. Typing cancels the remaining shell commands while the
workloads continue starting. Restart replays the sequence.

PostgreSQL 17 stores its cluster on the `postgres` PVC. Bazel runs
`initdb` once in `//website:postgres_snapshot` with the host build of
the same Nixpkgs PostgreSQL release as the ARM64 guest. The physical
snapshot assumes compatible 64-bit little-endian PostgreSQL builds.
SquashFS compresses the tar archive alongside the guest programs.
On an empty PVC, the PostgreSQL launcher unpacks it into a staging
directory, syncs it and renames it to `db`. Subsequent boots reuse
the browser's database, even when the bundled snapshot changes.

The guest catalog
maps `default/postgres` to `/data/postgres` on Unkernel's dedicated 4 GiB
sparse ext4 disk. Only claims supplied by the catalog bind through
`k8s-ir-browser`. The browser launcher checks the resolved writable mount
before starting PostgreSQL. The Market list HTTP server connects with libpq.
Once both Pods are Ready, the page checks `/healthz` for a successful query
against the groceries table and loads the app into a sandboxed iframe.
The iframe uses a private message port to reach the guest app through
`vm.fetch`. The VM has no external network backend. Database connections
use trust authentication inside this demo only. Use sample data and
trusted guest programs, since the shell can access the entire volume.

Follow a fresh rollout in the shell.

```sh
kubectl rollout restart deploy/market
kubectl get pods
kubectl rollout status deploy/market --timeout=90s
kubectl wait --for=condition=Ready pod --all --timeout=90s
kubectl get pods -o wide
```

Add an item, check it off, and inspect the row from the shell.

```sh
kubectl logs deploy/postgres
psql -c 'SELECT item, done FROM groceries ORDER BY id'
```

To check persistence, add an item, run the commands below, then reload
the page and check that the item is still present.

```sh
kubectl get pvc postgres -o yaml
kubectl rollout restart deploy/postgres
kubectl rollout status deploy/postgres --timeout=90s
psql -c 'SELECT item FROM groceries'
```

Restart recreates the guest and reattaches the disk from this browser's
origin-private file system (OPFS). Clearing site data removes it. If OPFS
is unavailable or another tab holds the disk, a temporary session is
marked at the top of the page. Changes in that session do not persist.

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
Memory and volume graphs scale from zero to fit the last minute of samples.

Each second the sampler reads CPU ticks from `/proc/PID/stat` and
proportional memory (PSS) from `smaps_rollup` for k8s-ir, PostgreSQL
and Market. Shared pages count proportionally toward
each process. **tmpfs & shared** uses the guest's `Shmem` counter minus
the apps' combined `Pss_Shmem` so those pages count only once.
**Linux & tools** is the remaining guest usage, including the kernel,
shell, kubectl and work by processes that exit between samples.
Process shares are approximate and capped at the guest total.

Volumes samples allocated blocks with `df -k /data /tmp` every three
seconds. The PostgreSQL figure includes ext4 overhead on its dedicated
disk. The tmpfs figure covers writable runtime files in `/tmp`. The
read-only tools image is excluded from writable volume usage.
Guest memory excludes host-side browser caches and WebAssembly overhead.

## Browser caching

Bazel fingerprints the final bytes of each static dependency using SHA-256.
The two circular Unkernel imports share a hashed directory. nginx gives
these URLs a one-year immutable lifetime. HTML, Markdown and license
URLs stay stable and revalidate on each visit. Run `bazel test //website:cache`
to check the generated URLs, imports and file hashes.

## Deploy

From a clean checkout, build the static directory and send just the site and
its nginx configuration to the existing Dokku app.

```sh
bazel build //website
tar --mode=u+rwX -cf - -C "$PWD/website/dokku" Dockerfile default.conf -C "$PWD/bazel-bin/website" site | dokku git:from-archive k8s-ir --
```
