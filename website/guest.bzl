"""Resolve the guest libraries from the ARM64 binary cache without running them."""

def _guest(ctx):
    result = ctx.execute([
        "nix", "build", "--max-jobs", "2", "--impure", "--out-link", "result",
        "--expr", """
        let host = import <nixpkgs> {};
            arm = import <nixpkgs> { system = "aarch64-linux"; };
        in host.writeText "guest-tools" (builtins.toJSON {
          lld = host.llvmPackages.lld;
          pg = arm.postgresql_17;
          hostPg = host.postgresql_17;
          pq = arm.postgresql_17.lib;
          patchelf = host.patchelf;
          squashfs = host.squashfsTools;
          httpd = host.darkhttpd;
          includes = with arm; [ glibc.dev linuxHeaders libevent.dev postgresql_17.dev sqlite.dev ];
          libraries = with arm; [
            glibc.out libevent.out libevent.openssl sqlite.out jansson.out
            openssl.out libbpf elfutils.out zlib.out zstd.out xz.out bzip2.out
          ];
        })
        """,
    ], environment = {"XDG_CACHE_HOME": str(ctx.path("cache"))}, timeout = 600)
    if result.return_code:
        fail(result.stderr)
    ctx.file("BUILD.bazel", 'exports_files(["manifest.json"])')
    ctx.file("manifest.json", ctx.read("result"))
    ctx.file("tools.bzl", "HTTPD = %s" % repr(json.decode(ctx.read("result"))["httpd"] + "/bin/darkhttpd"))

guest_tools = repository_rule(implementation = _guest, local = True, environ = ["NIX_PATH"])
