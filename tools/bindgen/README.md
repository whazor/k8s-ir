# C imports for handwritten LLVM IR

The Bazel build uses the Clang and LLVM versions selected together by Nix.
Clang's driver preprocesses the headers using its Nix sysroot. LibTooling
reads the resulting C translation unit, indexes function prototypes,
records and typedefs, and emits C wrappers only for requested imports.

## Add an import

1. Include the public header in `pkg/linux/imports.h`. For a new library,
   declare its Nix development output in `build/tools.bzl`, its include
   path in `build/bindings.bzl` and its link dependencies in `//:server`.
2. List the function in `pkg/linux/imports.txt`. For variadic functions,
   add a C function typedef named `varargs_<function>` describing the
   arguments after the last fixed parameter. One call shape is supported
   per function.
3. Build `bazel build //pkg/linux:imports_ir`. Inspect the signature in
   `bazel-bin/pkg/linux/imports_ir.ll`. Call `@c_<function>` directly
   in handwritten IR. The assembler imports the declaration, calling
   convention and attributes from the wrapper bitcode.
4. Run `bazel test //tests/abi //...` to exercise the wrapper boundary
   and server integrations. `bazel build //:optimized_ir` writes the
   linked, optimized module to `bazel-bin/optimized_ir.ll`.

The manifest also supports `field sockaddr_in sin_port` for record size
and member address helpers, `constant SIGTERM` for integer constants, and
`int_macro WEXITSTATUS` for single-int macro calls.

## ABI boundary

C records passed by value use pointers on the IR side. A record result
uses an output pointer as the first wrapper argument. Clang compiles the
actual call with the C prototype. The generator makes no register, stack,
padding or hidden-argument decisions. The current implementation targets
Linux x86-64. Opaque pointers cannot establish pointee types, memory
lifetimes or callback correctness. Bitfields are rejected. GNU transparent
union parameters use the first member's C type, which lets Clang perform
the conversion for socket address arguments.

`headers.cc` uses the public Clang AST. `assemble.cc` consumes LLVM bitcode
and verifies direct calls. `build/ir.bzl` runs llvm-link, internalization,
dead code elimination, optimization and verification. A future ABI library
can replace the C producer behind the same bitcode boundary. The ABI test
links a separately compiled C object to exercise a record return, a record
argument, narrow signed and unsigned arguments, a callback and a variadic
call. It also verifies rejection of an
incorrect IR signature and checks the optimized server for leftover wrappers.
