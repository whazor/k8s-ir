"""Compile the headers with the same Clang and Nix sysroot used by LibTooling."""
load("@tools//:paths.bzl", "BPF", "CLANG", "EVENT_DEV", "SQLITE_DEV", "SSL_DEV", "JANSSON_DEV")

def bindings(name, header, imports, includes = []):
    cc = CLANG + "/bin/clang -std=gnu17 -I. -I" + BPF + "/include -I" + EVENT_DEV + "/include -I" + SQLITE_DEV + "/include -I" + SSL_DEV + "/include -I" + JANSSON_DEV + "/include"
    cc += "".join([" -I" + path for path in includes])
    native.genrule(
        name = name + "_source",
        srcs = [header, imports],
        tools = ["//tools/bindgen:headers"],
        outs = [name + ".c"],
        cmd = """
            {cc} -E -P -x c -include $(location {header}) /dev/null > $@.i
            $(location //tools/bindgen:headers) $@.i $(location {imports}) $(location {header}) > $@
        """.format(cc = cc, header = header, imports = imports),
        tags = ["no-remote"],
    )
    native.genrule(
        name = name,
        srcs = [":" + name + "_source", header],
        outs = [name + ".bc"],
        cmd = cc + " -emit-llvm -c -O1 -Werror=incompatible-pointer-types $(location :" + name + "_source) -o $@",
        tags = ["no-remote"],
        visibility = ["//:__subpackages__"],
    )
