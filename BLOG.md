# k8s-ir: Kubernetes distro created in LLVM IR

In the homelab community that I am part of, it is not common to test a k8s cluster via continuous integration. However, for agents this kind of testing can give faster feedback and ideally also end-to-end testing. But spinning up a whole Kubernetes cluster is heavy, especially with Cilium and the components you would really want.

That is why I vibe coded [k8s-ir](https://k8s-ir.nanne.dev/) that implements a single-node Kubernetes distro written in LLVM-IR, and have its own [Bazel](https://bazel.build/) rules.

[Try it out in your browser](https://k8s-ir.nanne.dev/try.html) thanks to [Unkernel](https://unkernel.dev/), which runs Linux in WebAssembly.

## Benchmarks

The benchmarks show why this project created in LLVM-IR (this idea comes from Farid's [blog post](https://fzakaria.com/2026/11/27/programming-languages-are-for-humans)):

[![Whole-VM usage with HTTP policy enabled. k8s-ir used 1.4 mCPU and 289 MiB at idle, 99.9 mCPU and 284 MiB at 100 requests per second. Cilium on K3s used 90.7 mCPU and 1,087 MiB at idle, 195.2 mCPU and 1,088 MiB at 100 requests per second.](docs/assets/cilium-overhead.svg)](docs/assets/cilium-overhead.svg)

[![Verified responses per second for k8s-ir and Cilium on K3s. With no policy, 4,291 and 4,017. With L4 policy, 4,752 and 4,136. With HTTP policy, 2,405 and 1,413.](docs/assets/cilium-throughput.svg)](docs/assets/cilium-throughput.svg)

## Going next level with Bazel

Lets say you have a project with:

- K8S namespaces, network policies etc
- PostgreSQL via CPNG
- Your Rust App
- Browser testing

In Bazel, each of these things can be build and connected together.

<!-- fixture-graph -->

And Bazel can cache every step! Including whether a test passed! With k8s-ir having custom Bazel rules, we can take caching to whole new level where we cache the entire container and volume. This means that on my laptop, doing an entire Kubernetes cache restore to `SELECT 1` takes 260ms.

### Volume branching

When you also have FUSE, then you can use the copy-on-write volumes which allows database branching but also any other kind of application that has volumes. 

### Multiple workers

Finally, by running k8s-ir from Bazel, actually allows Bazel to do the CPU+Memory scheduling. This solves the problem where you have two schedulers that share resources. 

## Software Correctness

While I value correctness and also human understanding, for developer testing I actually value speed more. This makes developer tooling the perfect candidate for vibe coding. Also the most fun.

Here comes the disclaimers:

1. Do **not** recommend to run this project in **production**
2. Only run code you trust

Additionally, vibe-coding a project like this was only possible because of all the open-source efforts of Kubernetes and Cilium. In particular the re-using of their test suites.
