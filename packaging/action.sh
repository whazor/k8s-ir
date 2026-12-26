#!/usr/bin/env bash
# Build the hosted runner archive from the tested Debian release and Noble libraries.
set -euo pipefail
version=$(cat packaging/version)
arch=$(awk '/^Architecture: / {print $2}' bazel-bin/packaging/apt/Packages)
dest=${1:?output directory}
mkdir "$dest"
cp "bazel-bin/packaging/apt/k8s-ir_${version}_${arch}.deb" "$dest/"
cd "$dest"
docker run --rm -v "$PWD:/release:ro" ubuntu:24.04 bash -euc '
    apt-get update -qq >&2
    cd /tmp
    apt-get download libevent-2.1-7t64 libevent-core-2.1-7t64 \
        libevent-openssl-2.1-7t64 libevent-pthreads-2.1-7t64 >&2
    for package in /release/k8s-ir_*.deb libevent*.deb; do
        dpkg-deb -x "$package" bundle
    done
    cd bundle
    tar --sort=name --mtime=@0 --owner=0 --group=0 -czf - usr
' > "k8s-ir_${version}_${arch}.tar.gz"
sha256sum k8s-ir_${version}_${arch}.{deb,tar.gz} > SHA256SUMS
