# Kubernetes in LLVM IR

We want to build a high-performance Kubernetes distribution written directly in LLVM IR, inspired by Farid Zakaria’s articles:

- [Programming languages are for humans](https://fzakaria.com/2026/11/27/programming-languages-are-for-humans)
- [Keep it SSA, stupid](https://fzakaria.com/2026/11/28/keep-it-ssa-stupid)

### Goals

- Start a fresh Kubernetes cluster extremely fast, with minimal overhead.
- Achieve at least feature parity with K3s.
- Replace every Kubernetes component and containerd with efficient native LLVM IR implementations.
- Support nix-snapshotter for efficient, declarative container images.

### Architecture and tooling

- Modular monorepo with independently buildable components.
- Everything through Bazel, including builds, testing and code generation.
- Use Nix where appropriate for reproducible dependencies.
- Validate compatibility using the official Kubernetes conformance suite.
- Configure direnv with project-local kubectl and manage development clusters through bgjob.

### Linux and C interoperability

1. Use Clang LibTooling to parse C headers and discover types and functions.
2. Automatically generate C wrappers for imported functions.
3. Compile wrappers into LLVM IR using Clang.
4. Link and optimize everything with LLVM.

Avoid implementing ABI lowering manually or depending on unstable Clang CodeGen internals. Once LLVM’s reusable ABI lowering library matures, replace wrapper generation with direct ABI-correct IR generation.
