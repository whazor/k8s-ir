def _build(ctx, args):
    result = ctx.execute([
        "nix", "build", "--out-link", "result", "--max-jobs", "2",
        "--print-out-paths", "--impure",
    ] + args, environment = {"XDG_CACHE_HOME": str(ctx.path("cache"))}, timeout = 600)
    if result.return_code:
        fail(result.stderr)
    return result.stdout.strip()

def _system_tools(ctx):
    # The host compiler, its C++ headers and libLLVM must have the same ABI.
    config = ctx.which("llvm-config-21") or ctx.which("llvm-config")
    if not config:
        fail("Install LLVM 21 development tools or set --repo_env=K8S_IR_TOOLCHAIN=nix")
    llvm = ctx.execute([config, "--prefix"]).stdout.strip()
    if not ctx.path(llvm + "/bin/clang").exists:
        fail("Install Clang alongside LLVM in " + llvm)
    paths = {name: llvm for name in [
        "LLVM", "LLVM_LIB", "LLVM_DEV", "CLANG", "CLANG_LIB", "CLANG_DEV", "BPF_CLANG",
    ]}
    for name in [
        "GLIBC_BIN", "EVENT_DEV", "PQ_DEV", "PQ", "SQLITE_DEV", "JANSSON", "JANSSON_DEV",
        "SSL_DEV", "EVENT", "EVENT_SSL", "SQLITE", "PYTHON", "GIT", "CRUN", "CRIU",
        "FUSE_DEV", "FUSE", "BPF", "UAPI", "IP", "BUSYBOX", "SSL", "OPENSSL",
    ]:
        paths[name] = "/usr"
    paths["ARCH"] = {"aarch64": "arm64", "amd64": "amd64", "x86_64": "amd64"}[ctx.os.arch]
    paths["YAML_PATH"] = ""
    paths["TEST_PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    paths["IP_BIN"] = "/sbin/ip" if ctx.path("/sbin/ip").exists else "/usr/sbin/ip"
    paths["BUSYBOX_BIN"] = ctx.getenv("K8S_IR_BUSYBOX") or (
        "/bin/busybox.static" if ctx.path("/bin/busybox.static").exists else "/bin/busybox"
    )
    ctx.file("result", json.encode(paths))
    return paths

def _nix_tools(ctx):
    manifest = _build(ctx, ["--expr", """
        with import <nixpkgs> {};
        writeText "ir-tools.json" (builtins.toJSON {
          ARCH = stdenv.hostPlatform.go.GOARCH;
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
          # VM fixtures copy the interpreter and its stdlib into an initramfs.
          PYTHON = python3;
          YAML_PATH = "${python3Packages.pyyaml}/${python3.sitePackages}";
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
          TEST_PATH = lib.makeBinPath [ bash bubblewrap coreutils file zstd gawk gnugrep gnused findutils diffutils zip ];
        })
    """])
    paths = json.decode(ctx.read(manifest))
    paths["IP_BIN"] = paths["IP"] + "/bin/ip"
    paths["BUSYBOX_BIN"] = paths["BUSYBOX"] + "/bin/busybox"
    return paths

def _tools(ctx):
    default = "nix" if ctx.path("/etc/NIXOS").exists else "system"
    mode = ctx.getenv("K8S_IR_TOOLCHAIN", default)
    if mode not in ("system", "nix"):
        fail("K8S_IR_TOOLCHAIN must be system or nix")
    paths = _system_tools(ctx) if mode == "system" else _nix_tools(ctx)
    ctx.file("BUILD.bazel", 'exports_files(["paths.bzl"])')
    ctx.file("paths.bzl", "".join(["%s = %s\n" % (k, repr(v)) for k, v in paths.items()]))

linux_tools = repository_rule(implementation = _tools, local = True, environ = ["NIX_PATH"])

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
        guest_loader=${stdenv.cc.bintools.dynamicLinker}
        guest_cxx=${stdenv.cc.cc.lib}/lib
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
