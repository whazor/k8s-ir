"""Generate LLVM statement slots from the ordered SQL packages."""

load("@tools//:paths.bzl", "ARCH", "PYTHON")

def sqlite_program(name, srcs, statements, scripts):
    """Emit single-statement handles and reusable multi-statement runners."""
    native.genrule(
        name = name,
        srcs = srcs + ["//build:sqlite_program.py"],
        outs = [name + ".ll"],
        cmd = PYTHON + "/bin/python3 -B $(location //build:sqlite_program.py) " +
              "%s '%s' '%s' " % (ARCH, ",".join(statements), ",".join(scripts)) +
              " ".join(["$(locations %s)" % label for label in srcs]) + " > $@",
        tags = ["no-remote"],
    )
