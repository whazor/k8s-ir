#!/usr/bin/env bash
# Keep the release key and signing time out of Bazel actions and caches.
set -euo pipefail
key="${1:?signing key fingerprint}"
dest="${2:?new repository directory}"
mkdir "$dest"
cp "${APT_INPUT:-bazel-bin/packaging/apt}"/* "$dest/"
cd "$dest"
chmod 644 ./*
sed -i "1iDate: $(LC_ALL=C date -Ru)" Release
gpg --batch --export "$key" > k8s-ir.gpg
test -s k8s-ir.gpg
gpg --batch --local-user "$key" --clearsign --output InRelease Release
gpg --batch --local-user "$key" --detach-sign --output Release.gpg --armor Release
gpgv --keyring "$PWD/k8s-ir.gpg" InRelease
