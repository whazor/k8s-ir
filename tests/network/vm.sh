#!/usr/bin/env bash
set -euo pipefail
source "$1"
root="$TEST_TMPDIR/initramfs"
mkdir -p "$root"/{bin,sys,proc,dev,tmp,run,etc}
cp -L "$2" "$root/server"
cp -L "$3" "$root/bin/busybox"
ln -s busybox "$root/bin/sh"
cp build/cluster.py "$root/"
if [[ -f tools/oci/prepare.py ]]; then cp tools/oci/prepare.py "$root/"; fi
cp "${7:-tests/network/check.py}" "$root/check.py"
if [[ $# -ge 8 ]]; then
    cp "$8" "$root/fixture.json"
    cp tests/cilium/pod.py "$root/pod.py"
    "$9" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj /CN=auth.test \
        -addext subjectAltName=DNS:auth.test -keyout "$root/key.pem" -out "$root/crt.pem"
fi
# Include only the runtime and its shared libraries. No host filesystem
# mounts, network devices or elevated privileges are needed by QEMU.
for file in "$4/bin/python3" "$5" "$6"; do install -D "$file" "$root$file"; done
mkdir -p "$root$4/lib"
cp -r "$4"/lib/python3.* "$root$4/lib/"
ldd "$2" "$4/bin/python3" "$5" "$6" "$4"/lib/python3.*/lib-dynload/*.so |
    awk '/=> \/nix/ {print $3} /^[[:space:]]*\/nix.* \(0x/ {print $1}' |
    sort -u | while read -r lib; do install -D "$lib" "$root$lib"; done
for driver in llc stp bridge veth overlay; do
    path="$(find "$modules/kernel" -name "$driver.ko*" -print -quit)"
    [[ -n "$path" ]] || continue
    case "$path" in
        *.xz) xz -dc "$path" ;;
        *.zst) zstd -dc "$path" ;;
        *) cat "$path" ;;
    esac > "$root/$driver.ko"
done
cat > "$root/guest" <<'INIT'
#!/bin/sh
export PATH=/bin
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
mount -t cgroup2 none /sys/fs/cgroup
for module in llc stp bridge veth overlay; do
    [ ! -e /$module.ko ] || insmod /$module.ko
done
ip link set lo up
export K8S_IR_CGROUP=/sys/fs/cgroup/k8s-ir
mkdir "$K8S_IR_CGROUP"
export TEST_TMPDIR=/tmp
INIT
echo "if $4/bin/python3 -B /check.py /server /bin/busybox ebpf; then echo NETWORK_VM_PASS; fi" >> "$root/guest"
echo 'poweroff -f' >> "$root/guest"
cat > "$root/init" <<'INIT'
#!/bin/sh
# crun needs a mountable root for pivot_root, not the initial ramfs.
/bin/busybox mkdir /system
/bin/busybox mount -t tmpfs tmpfs /system
/bin/busybox cp -a /bin /etc /sys /proc /dev /tmp /run /nix /server /check.py /cluster.py /guest /*.ko /system/
if [ -f /prepare.py ]; then /bin/busybox cp /prepare.py /system/; fi
if [ -f /fixture.json ]; then /bin/busybox cp /pod.py /fixture.json /key.pem /crt.pem /system/; fi
exec /bin/busybox switch_root /system /guest
INIT
chmod +x "$root/init" "$root/guest"
(cd "$root"; find . -print0 | cpio --null --quiet -o -H newc --owner=0:0) > "$TEST_TMPDIR/initrd"
accel=tcg cpu=max
if [[ -w /dev/kvm ]]; then accel=kvm cpu=host; fi
timeout 160 "$qemu" -accel "$accel" -cpu "$cpu" -smp 1 -m 768 -nodefaults -display none -serial stdio \
    -nic none -no-reboot -kernel "$kernel" -initrd "$TEST_TMPDIR/initrd" \
    -append 'console=ttyS0 rdinit=/init panic=-1 quiet' | tee "$TEST_TMPDIR/console"
grep -q '^NETWORK_VM_PASS' "$TEST_TMPDIR/console"
