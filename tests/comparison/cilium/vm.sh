#!/usr/bin/env bash
set -euo pipefail
source "$1"
[[ -w /dev/kvm ]] || { echo "Hardware virtualization is required for comparable timings"; exit 1; }
root="$TEST_TMPDIR/initramfs"
mkdir -p "$root"/{bin,dev,new,stage}
cp -L "$6" "$root/bin/busybox"
ln -s busybox "$root/bin/sh"
cp -L "$5" "$root/stage/server"
cp -L "$3" "$root/stage/install.yaml"
cp -L "$4" "$root/stage/probe"
cp build/cluster.py tests/comparison/cilium/{guest.sh,run.py} "$root/stage/"
drivers="virtio_ring virtio virtio_pci_modern_dev virtio_pci_legacy_dev virtio_pci virtio_blk crc16 mbcache jbd2 ext4"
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
exec switch_root /new /guest.sh
EOF_INIT
chmod +x "$root/init" "$root/stage/"{guest.sh,probe,server}
(cd "$root"; find . -print0 | cpio --null --quiet -o -H newc --owner=0:0) > "$TEST_TMPDIR/initrd"
for mode in ${BENCH_ORDER:-cilium ir}; do
    [[ "$mode" == ir || "$mode" == cilium ]] || exit 1
    log="$TEST_UNDECLARED_OUTPUTS_DIR/$mode.log"
    TMPDIR="$TEST_TMPDIR" timeout 330 "$qemu" -accel kvm -cpu host -smp 2 -m 4096 \
        -nodefaults -display none -serial stdio -nic none -no-reboot \
        -kernel "$kernel" -initrd "$TEST_TMPDIR/initrd" \
        -drive "file=$2,if=virtio,format=raw,snapshot=on" \
        -append "bench=$mode console=ttyS0 rdinit=/init panic=-1 quiet" | tee "$log"
    grep -q '^BENCH_PASS' "$log"
    sed -n 's/^RESULT //p' "$log" | tr -d '\r' > "$TEST_UNDECLARED_OUTPUTS_DIR/$mode.json"
done
"$guest_python" -B tests/comparison/cilium/report.py "$TEST_UNDECLARED_OUTPUTS_DIR"/*.json
