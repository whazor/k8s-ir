# k8s-ir: vibe-coded Kubernetes in LLVM IR

If I change a network policy in my homelab, I want CI to tell me whether my app can still reach PostgreSQL. Ideally before I merge it. Especially if an agent wrote the policy.

I don’t see many people in our homelab community testing their clusters that way. I get why. Starting Kubernetes, installing Cilium and waiting for the database adds up quickly when you want to run a test after every edit.

So I vibe-coded [k8s-ir](https://github.com/whazor/k8s-ir), a single-node Kubernetes implementation in LLVM IR with its own [Bazel](https://bazel.build/) rules. The idea of writing LLVM IR directly came from Farid Zakaria’s [Programming languages are for humans](https://fzakaria.com/2026/11/27/programming-languages-are-for-humans).

[Try it in your browser](https://k8s-ir.nanne.dev/try.html). Watch `kubectl` roll out PostgreSQL and Market list, add something to the shopping list, then reload the page. The database lives in your browser.

## What does a test cluster cost?

I ran k8s-ir and Cilium on K3s in separate VMs, each with two vCPUs and 4 GiB of RAM. With HTTP policy enabled, I measured a minute at idle and a minute at 100 requests per second. The figures include the whole VM, right down to the kernel and the test Pods.

At idle, k8s-ir used **1.4 mCPU and 289 MiB**. Cilium on K3s used **90.7 mCPU and 1,087 MiB**. I ran each stack twice, reversing the order the second time.

[![Whole-VM usage with HTTP policy enabled. k8s-ir used 1.4 mCPU and 289 MiB at idle, 99.9 mCPU and 284 MiB at 100 requests per second. Cilium on K3s used 90.7 mCPU and 1,087 MiB at idle, 195.2 mCPU and 1,088 MiB at 100 requests per second.](docs/assets/cilium-overhead.svg)](docs/assets/cilium-overhead.svg)

In a separate throughput test, a client Pod opened a new connection for each request through a Kubernetes Service and checked every response. With HTTP policy enabled, k8s-ir handled **2,405 requests per second** and Cilium on K3s handled **1,413**.

[![Verified responses per second for k8s-ir and Cilium on K3s. With no policy, 4,291 and 4,017. With L4 policy, 4,752 and 4,136. With HTTP policy, 2,405 and 1,413.](docs/assets/cilium-throughput.svg)](docs/assets/cilium-throughput.svg)

That’s one client sending one request at a time to one backend. k8s-ir implements a [subset of Cilium’s policies](https://github.com/whazor/k8s-ir/tree/main/tests/cilium). These numbers tell me what it costs to run this particular test.

## What should Bazel rerun when I change a button?

This is the part I’m most excited about. Say I change the checkbox in Market list. I want Chromium to click it, reload the page and check that PostgreSQL remembered the change. Why should that involve running `initdb` again?

I split the setup into two branches. One initializes PostgreSQL and saves the database volume alongside a checkpoint of the Kubernetes API. The other builds the app. The browser test brings them together.

Click a file or target in the graph to see the code behind it.

<!-- fixture-graph -->

Try running the same test twice.

```bash
bazel test //tests/market:browser
bazel test //tests/market:browser --nocache_test_results
```

With unchanged inputs, Bazel can reuse a passing result. That second command forces the test to run again. It starts fresh Pods and opens Chromium, but it can still reuse the prepared database. Changing the checkbox also invalidates the browser test while leaving the database reusable.

In a [separate PostgreSQL benchmark](https://k8s-ir.nanne.dev/docs/benchmarks.html#postgresql-startup), the median time from starting the test runner to verifying a SQL read dropped from **1,004 ms to 282 ms** when I reused expanded database layers. I ran each setup seven times, excluding Bazel startup, image staging and checkpoint creation.

### Branching a database

Two tests can start with the same shopping list. One deletes every item while the other checks off the tomatoes. Each gets its own writable layer, so neither sees the other’s changes.

For large database files, [block-level copy-on-write](https://k8s-ir.nanne.dev/docs/volumes.html) uses FUSE to copy just the blocks a test changes. It works for any application that writes to a volume.

### Running tests in parallel

Each test gets its own cluster. Bazel can schedule those tests alongside the rest of the build using its CPU and memory budgets. I also get to use the same namespace and resource names in every test.

## How much do I trust it?

I’m happy to trade some fidelity for a faster feedback loop while I’m developing. If I’m testing whether CloudNativePG can provision a database, though, starting with a ready-made database would skip the very thing I want to test. In [that test](https://k8s-ir.nanne.dev/docs/fixtures.html#test-cloudnativepg), I cache the CRDs and run the real controller.

I use k8s-ir for **trusted development and test workloads only**. I wouldn’t run it in production.

The most useful thing Kubernetes and Cilium gave me was their tests. I can run the upstream Kubernetes conformance binary against k8s-ir and use Cilium’s own Go callbacks to decide which requests should get through. That made vibe-coding this much more fun. I could ask an agent to implement a policy and let Cilium tell me when it got it wrong.
