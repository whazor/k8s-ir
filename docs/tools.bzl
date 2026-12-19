"""Keep Markdown and the self-hosted web font out of the cluster toolchain."""

def _tools(ctx):
    result = ctx.execute([
        "nix", "build", "--max-jobs", "2", "--impure", "--out-link", "result",
        "--print-out-paths", "--expr", """
        with import <nixpkgs> {};
        writeText "docs-tools" (builtins.toJSON {
          python = python3.withPackages (ps: [ ps.markdown ]);
          font = inter.src;
        })
        """,
    ], environment = {"XDG_CACHE_HOME": str(ctx.path("cache"))}, timeout = 600)
    if result.return_code:
        fail(result.stderr)
    paths = json.decode(ctx.read(result.stdout.strip()))
    ctx.symlink(paths["font"] + "/web/InterVariable.woff2", "inter.woff2")
    ctx.symlink(paths["font"] + "/LICENSE.txt", "inter-license.txt")
    ctx.file("BUILD.bazel", 'exports_files(["inter.woff2", "inter-license.txt"])')
    ctx.file("tools.bzl", "PYTHON = %r" % (paths["python"] + "/bin/python3"))

docs_tools = repository_rule(implementation = _tools, local = True, environ = ["NIX_PATH"])
