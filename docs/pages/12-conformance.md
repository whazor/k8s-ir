Reference | conform

# Conformance

Bazel discovers 424 Kubernetes v1.34.1 conformance specifications from the pinned upstream binary. Each has an independent test target and cache entry.

## Find a case

```bash
bazel query 'tests(//:conformance)'
bazel query 'attr(env, "Daemon set", tests(//:conformance))'
```

Labels encode the upstream source path and line number. For example, `apps_daemon_set_385` selects the rolling update specification at `apps/daemon_set.go:385`.

## Run a selection

Configure the [Bazel workload launcher](testing.html#run-workload-tests) before running these tests.

```bash
bazel test --config=pods //tests/conformance:apps_daemon_set_385
bazel test --config=pods --jobs=2 //:upstream
```

The focused upstream suite includes 107 cases. The default test command includes that suite. Other groups such as `//tests:volumes` and `//tests:api_lifecycle` share the same individual targets.

## Run the full suite

```bash
bazel test --config=pods --jobs=2 --keep_going //:conformance
```

Expect failures. Each case gets a fresh database, TLS credentials, kubeconfig and private writable container layers. A case only passes if the upstream JUnit report contains exactly the selected successful spec. A skipped spec fails the target.

Inspect `bazel-testlogs/tests/conformance/<target>/test.log` for the upstream assertion. To investigate a flaky case, force repeated fresh runs.

```bash
bazel test --config=pods --jobs=2 --runs_per_test=3 --nocache_test_results //tests/conformance:apps_rc_114
```

## Known limits

The expanded local check passed **138 of 139** selected conformance cases. The full set of 424 has not been verified.

- **ReplicationController lifecycle.** In `apps_rc_114`, Nginx tries to change file ownership to UID 100. The rootless container maps a single UID. Pods can briefly become ready before exiting, and a concurrent status update can return HTTP 409. One of three repeat runs failed.
- **DaemonSet rollback.** `apps_daemon_set_443` needs at least two schedulable nodes. The server currently provides one.

The API implements a subset of Kubernetes. Protobuf decoding, OpenAPI and admission are partial. Use this cluster for development and CI on trusted machines.
