"""Assemble each handwritten IR module against Clang's actual bitcode interface."""
load("@tools//:paths.bzl", "LLVM")

def ir_object(name, src, bindings = "//pkg/linux:wrappers"):
    native.genrule(
        name = name,
        srcs = [src, bindings],
        tools = ["//tools/bindgen:assemble"],
        outs = [name + ".bc"],
        cmd = "$(location //tools/bindgen:assemble) $(location %s) $(location %s) $@" % (bindings, src),
        tags = ["no-remote"],
        visibility = ["//:__pkg__"],
    )

def ir_program(name, modules):
    native.genrule(
        name = name + "_linked",
        srcs = modules,
        outs = [name + ".linked.bc"],
        cmd = LLVM + "/bin/llvm-link $(SRCS) -o $@",
        tags = ["no-remote"],
    )
    native.genrule(
        name = name,
        srcs = [":" + name + "_linked"],
        outs = [name + ".bc"],
        cmd = LLVM + "/bin/opt -passes='internalize,globaldce,default<O2>,verify' -internalize-public-api-list=main $< -o $@",
        tags = ["no-remote"],
    )

def ir_listing(name, module):
    native.genrule(
        name = name,
        srcs = [module],
        outs = [name + ".ll"],
        visibility = ["//tests/abi:__pkg__"],
        cmd = LLVM + "/bin/llvm-dis $< -o $@",
        tags = ["manual", "no-remote"],
    )

def ir_package(primary = None, exclude = []):
    """Assemble local modules separately and export the package's linker inputs."""
    modules = []
    for src in native.glob(["*.ll"], exclude = exclude):
        # Keep legacy :object labels and their cached output names.
        name = "object" if src == primary else src[:-3]
        ir_object(name = name, src = src)
        modules.append(":" + name)
    native.filegroup(name = "objects", srcs = modules, visibility = ["//:__pkg__"])
    native.filegroup(name = "sql", srcs = native.glob(["*.sql"]), visibility = ["//:__pkg__"])
