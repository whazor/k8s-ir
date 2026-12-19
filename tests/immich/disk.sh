#!/usr/bin/env bash
set -euo pipefail
source "$1"
root="$(mktemp -d)"
# Staged Nix closures contain read-only directories.
trap 'find "$root" -type d -exec chmod u+w {} +; rm -rf "$root"' EXIT
mkdir -p "$root"/{bin,sys,proc,dev,tmp,run,etc,nix/store,app,controllers/bin}
while read -r path; do cp -a "$path" "$root/nix/store/"; done < "$guest_paths"
cp -a "$(dirname "$(realpath "$2")")" "$root/store"
cp -rL "$(dirname "$3")" "$root/app/chart"
cp -L "$(dirname "$4")"/../bin/* "$root/controllers/bin/"
cp -L "$5" "$root/bin/kubectl"
cp -L "$6" "$root/bin/flux"
mkfs.ext4 -q -F -m 0 -d "$root" "$7" 8G
