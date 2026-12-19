#!/usr/bin/env bash
set -euo pipefail
source "$1"
root="$(mktemp -d)"
trap 'find "$root" -type d -exec chmod u+w {} +; rm -rf "$root"' EXIT
mkdir -p "$root"/{bin,sbin,usr/bin,usr/sbin,sys,proc,dev,tmp,run,etc,root,opt,nix/store,lib/modules,var/lib/rancher/k3s/agent/images}
cat "$guest_paths" "$5" | sort -u | while read -r path; do cp -a "$path" "$root/nix/store/"; done
cp -a "$modules" "$root/lib/modules/"
ln -s "$4/bin/modprobe" "$root/sbin/modprobe"
ln -s "$guest_python" "$root/bin/python3"
cp -L "$2" "$root/bin/k3s"
cp -L "$3" "$root/bin/kubectl"
"$guest_python" -B "$6" "$root/var/lib/rancher/k3s/agent/images/bench.tar" "$7" "$8"
mkfs.ext4 -q -F -m 0 -d "$root" "$9" 8G
