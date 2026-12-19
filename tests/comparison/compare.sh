#!/usr/bin/env bash
set -euo pipefail
# No access to the user's kubeconfig, host network, container sockets or data.
bwrap --unshare-all --die-with-parent --clearenv \
  --ro-bind /nix/store /nix/store --proc /proc --dev /dev --tmpfs /tmp \
  --dir /etc --dir /run --dir /var --chdir /tmp \
  --setenv PATH "$PATH" --setenv HOME /tmp --setenv GOMAXPROCS 2 \
  --ro-bind "$3" /k3s --ro-bind "$4" /kubectl --ro-bind "$5" /ir \
  --ro-bind "$6" /compare.py "$1" /compare.py "$2" \
  | tee "$TEST_UNDECLARED_OUTPUTS_DIR/comparison.json"
