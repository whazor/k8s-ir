#!/usr/bin/env bash
set -euo pipefail
mode="$1"
source "$2"
root="$TEST_TMPDIR/initramfs"
mkdir -p "$root"/{bin,dev,new,stage/tests/{cluster-template,immich}}
cp -L "$5" "$root/bin/busybox"
ln -s busybox "$root/bin/sh"
cp -L "$4" "$root/stage/server"
cp build/cluster.py "$root/stage/"
cp tests/cluster-template/{gitops,serve}.py "$root/stage/tests/cluster-template/"
cp tests/immich/{*.yaml,immich_test.py,measure.py} "$root/stage/tests/immich/"

# Load modules before switching from the initramfs to the private disk.
drivers="virtio_ring virtio virtio_pci_modern_dev virtio_pci_legacy_dev virtio_pci virtio_blk crc16 mbcache jbd2 ext4 overlay llc stp bridge veth"
for driver in $drivers; do
    path="$(find "$modules/kernel" -name "$driver.ko*" -print -quit)"
    [[ -n "$path" ]] || continue
    case "$path" in
        *.xz) xz -dc "$path" ;;
        *.zst) zstd -dc "$path" ;;
        *) cat "$path" ;;
    esac > "$root/$driver.ko"
done
cat > "$root/init" <<EOF_INIT
#!/bin/sh
set -e
export PATH=/bin
/bin/busybox --install -s /bin
mount -t devtmpfs dev /dev
for driver in $drivers; do
    [ ! -e /\$driver.ko ] || insmod /\$driver.ko
done
sleep 1
mount -t ext4 /dev/vda /new
cp -a /stage/. /new/
cp /bin/busybox /new/bin/
ln -s busybox /new/bin/sh
exec switch_root /new /guest
EOF_INIT
cat > "$root/stage/guest" <<EOF_GUEST
#!/bin/sh
set -e
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t devtmpfs dev /dev
mount -t cgroup2 none /sys/fs/cgroup
ip link set lo up
chown -Rh 0:0 /store
export K8S_IR_NETWORK=$mode
export K8S_IR_CGROUP=/sys/fs/cgroup/k8s-ir
mkdir "\$K8S_IR_CGROUP"
export GIT_EXEC_PATH=$guest_git/libexec/git-core
export PATH=$guest_git/bin:\$GIT_EXEC_PATH:/bin
export GOMAXPROCS=2 TEST_TMPDIR=/tmp PYTHONPATH=tests/cluster-template
export CHART=/app/chart/manifest.json CONTROLLER_INDEX=/controllers/chart/index FLUX=/bin/flux
export K8S_IR_SNAPSHOT=/store/catalog.json IMMICH_BENCHMARK=1
if $guest_python -Bu cluster.py /server /bin/kubectl tests/immich/immich_test.py --; then
    echo IMMICH_VM_PASS
fi
sync
poweroff -f
EOF_GUEST
chmod +x "$root/init" "$root/stage/guest"
(cd "$root"; find . -print0 | cpio --null --quiet -o -H newc --owner=0:0) > "$TEST_TMPDIR/initrd"
# QEMU writes only to a temporary overlay. No host filesystems or NICs.
TMPDIR="$TEST_TMPDIR" timeout 360 "$qemu" -accel kvm -cpu host -smp 2 -m 8192 \
    -nodefaults -display none -serial stdio -nic none -no-reboot \
    -kernel "$kernel" -initrd "$TEST_TMPDIR/initrd" \
    -drive "file=$3,if=virtio,format=raw,snapshot=on" \
    -append 'console=ttyS0 rdinit=/init panic=-1 quiet' | tee "$TEST_TMPDIR/console"
grep -q '^IMMICH_VM_PASS' "$TEST_TMPDIR/console"
