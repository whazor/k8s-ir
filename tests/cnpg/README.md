# Start PostgreSQL through CloudNativePG

```sh
bazel test --jobs=1 --runs_per_test=5 --nocache_test_results --test_output=all //tests/cnpg:operator
```

The [Bazel fixture](BUILD.bazel) checkpoints the API server after installing
the namespace and CRDs. Changing the test script reuses this local checkpoint.
Each test generates fresh TLS and bearer credentials, starts the pinned
CloudNativePG 1.31 controller in the server's private network and requests
one PostgreSQL 17.6 instance. The controller runs as a test process with
admin access. The database runs in a Pod with the operator's init containers,
a private PVC and a projected service account token. The test waits for
the primary, checks ownership, storage and Service configuration, then
uses kubectl exec to write and read a row in the app database.

The fixture supplies an external webhook certificate and explicitly sets
bootstrap and probe options. It exercises reconciliation without installing
the operator Deployment or registering admission webhooks. The PostgreSQL
image is pinned for this test and reports an unsupported OS distribution.

Pass `users` to `k8s_test` on an image-backed checkpoint to enable the
authenticated API. The first user is the kubeconfig identity. Only explicitly
configured `system:serviceaccount:<namespace>:<name>` identities are available
to matching projected token requests with the default audience. These test
tokens live for the branch and have no rotation or expiration.

Five serial runs on this Linux x86-64 machine gave these median times.

| Interval | Median |
| --- | ---: |
| Runner start to API ready | 211 ms |
| Cluster creation to verified SQL | 4.06 s |
| Runner start to verified SQL | 4.32 s |

The intervals overlap and exclude Bazel startup, image downloads, checkpoint
construction and shutdown. For application tests that only need a populated
database, use the [cached PostgreSQL volume fixture](../state/).
