def _build(ctx, args):
    result = ctx.execute([
        "nix", "build", "--out-link", "result", "--max-jobs", "2",
        "--print-out-paths", "--impure",
    ] + args, environment = {"XDG_CACHE_HOME": str(ctx.path("cache"))}, timeout = 600)
    if result.return_code:
        fail(result.stderr)
    return result.stdout.strip()

def _tools(ctx):
    manifest = _build(ctx, ["--expr", """
        with import <nixpkgs> {};
        writeText "ir-tools.json" (builtins.toJSON {
          CLANG = clang;
          GLIBC_BIN = glibc.bin;
          CLANG_DEV = llvmPackages.libclang.dev;
          CLANG_LIB = llvmPackages.libclang.lib;
          LLVM = llvmPackages.llvm.out;
          LLVM_DEV = llvmPackages.llvm.dev;
          LLVM_LIB = llvmPackages.llvm.lib;
          EVENT_DEV = libevent.dev;
          PQ_DEV = postgresql_17.dev;
          PQ = postgresql_17.lib;
          SQLITE_DEV = sqlite.dev;
          JANSSON = jansson.out;
          JANSSON_DEV = jansson.dev;
          SSL_DEV = openssl.dev;
          EVENT = libevent.out;
          EVENT_SSL = libevent.openssl;
          SQLITE = sqlite.out;
          PYTHON = python3;
          GIT = gitMinimal;
          CRUN = crun;
          CRIU = criu;
          FUSE_DEV = fuse3.dev;
          FUSE = fuse3.out;
          BPF = libbpf;
          BPF_CLANG = llvmPackages.clang-unwrapped;
          UAPI = linuxHeaders;
          IP = iproute2;
          BUSYBOX = pkgsStatic.busybox;
          SSL = openssl.out;
          OPENSSL = openssl.bin;
          TEST_PATH = lib.makeBinPath [ bash bubblewrap coreutils file gawk gnugrep gnused findutils diffutils zip ];
        })
    """])
    paths = json.decode(ctx.read(manifest))
    ctx.file("BUILD.bazel", 'exports_files(["paths.bzl"])')
    ctx.file("paths.bzl", "".join(["%s = %s\n" % (k, repr(v)) for k, v in paths.items()]))

nix_tools = repository_rule(implementation = _tools, local = True, environ = ["NIX_PATH"])

def _policy_tools(ctx):
    manifest = _build(ctx, ["--expr", """
        with import <nixpkgs> {};
        writeText "policy-test-tools" ''
          GO = "${go}"
          YAML = "${python3Packages.pyyaml}"
          KMOD = "${kmod}"
          KMOD_PATHS = "${closureInfo { rootPaths = [ kmod ]; }}/store-paths"
        ''
    """])
    ctx.file("BUILD.bazel", 'exports_files(["paths.bzl"])')
    ctx.file("paths.bzl", ctx.read(manifest))

policy_tools = repository_rule(implementation = _policy_tools, local = True, environ = ["NIX_PATH"])

def _image(ctx):
    image = _build(ctx, ["--file", str(ctx.path(ctx.attr.src))])
    ctx.file("BUILD.bazel", 'exports_files(["image"])')
    ctx.file("image", image)

nix_image = repository_rule(
    implementation = _image,
    attrs = {"src": attr.label(mandatory = True)},
    local = True,
    environ = ["NIX_PATH"],
)

def _net_vm(ctx):
    paths = _build(ctx, ["--expr", """
      with import <nixpkgs> {};
      writeText "network-vm" ''
        kernel=${linux}/bzImage
        modules=${linux.modules}/lib/modules/${linux.modDirVersion}
        qemu=${qemu_kvm}/bin/qemu-system-x86_64
        export PATH=${lib.makeBinPath [ glibc.bin cpio xz zstd e2fsprogs ]}:$PATH
        guest_paths=${closureInfo { rootPaths = [
          python3 gitMinimal crun iproute2 libevent.out libevent.openssl
          sqlite.out openssl.out jansson.out libbpf
        ]; }}/store-paths
        guest_git=${gitMinimal}
        guest_python=${python3}/bin/python3
      ''
    """])
    ctx.file("BUILD.bazel", 'exports_files(["vm.env"])')
    ctx.file("vm.env", ctx.read(paths))

network_vm = repository_rule(implementation = _net_vm, local = True, environ = ["NIX_PATH"])

def _browser_tools(ctx):
    runner = _build(ctx, ["--expr", """
        with import <nixpkgs> {};
        writeShellScript "playwright.sh" ''
          export NODE_PATH=${playwright-test}/lib/node_modules
          export PLAYWRIGHT_BROWSERS_PATH=${playwright-driver.browsers}
          exec ${nodejs}/bin/node ${playwright-test}/lib/node_modules/@playwright/test/cli.js "$@"
        ''
    """])
    ctx.file("BUILD.bazel", 'exports_files(["playwright.sh"])')
    ctx.file("playwright.sh", ctx.read(runner))

browser_tools = repository_rule(implementation = _browser_tools, local = True, environ = ["NIX_PATH"])

def _deb_tools(ctx):
    manifest = _build(ctx, ["--expr", """
        with import <nixpkgs> {};
        writeText "deb-tools.bzl" ''
          DPKG = "${dpkg}/bin/dpkg-deb"
          PATCHELF = "${patchelf}/bin/patchelf"
        ''
    """])
    ctx.file("BUILD.bazel", 'exports_files(["tools.bzl"])')
    ctx.file("tools.bzl", ctx.read(manifest))

deb_tools = repository_rule(implementation = _deb_tools, local = True, environ = ["NIX_PATH"])
