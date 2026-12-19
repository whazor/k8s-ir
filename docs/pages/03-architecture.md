Getting started | layers

# Architecture

One server process handles the Kubernetes API, reconciles workloads and tracks container processes. SQLite holds the object store and the watch history.

## Request path

The loopback listener in `cmd/server` hands HTTP requests to `pkg/apiserver`. Routing selects the resource, namespace, name and subresource. SQL statements implement object mutations, admission checks and status updates.

A successful change advances the resource version. Watches can replay recent changes, then stream new ones. The shared history retains 512 changes and supports 256 concurrent streams. A client with an expired version must list again.

## Pod lifecycle

1. A client submits a Pod or a controller creates one from a workload template.
2. The scheduler assigns eligible Pods to `local`. The runtime resolves the image from the configured bundle or catalog.
3. The launcher prepares namespaces and mounts, then invokes `crun`. Containers in a catalog Pod share the Pod IP.
4. The server observes process starts, probe outcomes and exits. Changes flow back through the Pod status and watch stream.

A Running Pod can still be unready. Check the Ready condition before sending traffic.

## Build layout

Bazel packages using `ir_package` discover local `*.ll` and `*.sql` files. Each IR module compiles separately. The root `BUILD.bazel` lists packages in schema initialization order.

The `sqlite_program` rule generates LLVM bindings for SQL files. Bazel runs the linked server with `--check-sql` to validate queries against its in-memory schema and custom functions. Each running server owns one SQLite connection. It prepares shared statements at startup and larger scripts on first use. For example, the readiness timer reuses all six statements in `probe_due.sql` every 200 ms while probes are active.

| Directory | Responsibility |
| --- | --- |
| `pkg/apiserver` | Routing, TLS and discovery |
| `pkg/storage` | Object state and transactions |
| `pkg/controllers` | Workload reconciliation |
| `pkg/runtime` | Container launch, mounts and probes |
| `pkg/network` | Pod links, DNS and Services |
| `pkg/watch` | Selectors and change streams |
| `pkg/linux` | Generated C bindings |

## Inspect the IR

```bash
bazel build //:optimized_ir
bazel test //tests/abi //tests/sqlite
```

Inspect `bazel-bin/optimized_ir.ll` for the linked, optimized program. The ABI test checks generated bindings, callbacks and inlining. The SQLite test checks statement reuse and transaction recovery.
