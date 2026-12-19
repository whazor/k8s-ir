#!/usr/bin/env bash
set -euo pipefail
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export GNUPGHOME="$tmp/gnupg"
mkdir -m 700 "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase '' --quick-generate-key 'k8s-ir CI' ed25519 sign 1d
bash packaging/sign.sh 'k8s-ir CI' "$tmp/apt"
docker run --rm -v "$tmp/apt:/repo:ro" ubuntu:24.04 bash -euc '
    echo "deb [signed-by=/repo/k8s-ir.gpg] file:/repo ./" >/etc/apt/sources.list.d/k8s-ir.list
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends k8s-ir >/dev/null
    k8s-ir --check-sql
    k8s-ir-prepare --image registry.k8s.io/e2e-test-images/busybox:1.37.0-1 /tmp/catalog
    test -s /tmp/catalog/catalog.json
    test -x /usr/bin/crun && test -x /usr/sbin/ip
'
