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
token_check=false
python_root=$4
if [[ -n ${K8S_IR_LIBBPF:-} && ( -n ${K8S_IR_BPF_TOKEN:-} || -n ${K8S_IR_LINUX_SANDBOX:-} ) ]]; then
    token_check=true
    # The sandbox re-executes sys.executable. Include the interpreter itself.
    python_root=${guest_python%/bin/python3}
fi
# Include only the runtime and its shared libraries. No host filesystem
# mounts, network devices or elevated privileges are needed by QEMU.
for file in "$python_root/bin/python3" "$5" "$6"; do install -D "$file" "$root$file"; done
mkdir -p "$root$python_root/lib"
cp -r "$python_root"/lib/python3.* "$root$python_root/lib/"
ldd "$2" "$python_root/bin/python3" "$5" "$6" "$python_root"/lib/python3.*/lib-dynload/*.so |
    awk '/=> \/nix/ {print $3} /^[[:space:]]*\/nix.* \(0x/ {print $1}' |
    sort -u | while read -r lib; do install -D "$lib" "$root$lib"; done
# The optional token check uses the same server, BPF object and traffic assertions.
# Neither the helper nor the sandbox runs with host privileges.
if "$token_check"; then
    mkdir -p "$root"/{lib,lib64,usr/lib}
    cp -L "${K8S_IR_BPF_TOKEN:?missing token helper}" "$root/bpf-token"
    cp -L "${K8S_IR_LINUX_SANDBOX:?missing Bazel linux-sandbox}" "$root/linux-sandbox"
    cp -L "$K8S_IR_LIBBPF" "$root/libbpf.so.1"
    cp -L tests/network/{branches,token_check}.py pkg/network/connect4.bpf.o "$root/"
    # Use the actual loader from the guest, even on hosts where /lib64
    # contains a nix-ld shim. The prebuilt Bazel sandbox also needs libstdc++.
    install -D "$guest_loader" "$root/lib64/ld-linux-x86-64.so.2"
    ln -s "$guest_cxx" "$root/lib/cxx"
    for file in "$root/bpf-token" "$root/linux-sandbox" "$root/libbpf.so.1"; do
        if ! libs=$(LD_LIBRARY_PATH="$guest_cxx" ldd "$file" 2>&1); then
            [[ "$libs" == *"not a dynamic executable"* || "$libs" == *"statically linked"* ]] || { echo "$libs" >&2; exit 1; }
            continue
        fi
        if [[ $libs == *"not found"* ]]; then echo "$libs" >&2; exit 1; fi
        awk '$2 == "=>" && $3 ~ /^\// {print $3} $1 ~ /^\/nix\// {print $1}' <<< "$libs" |
            while read -r lib; do install -D "$lib" "$root$lib"; done
    done
fi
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
if "$token_check"; then
    cat >> "$root/guest" <<INIT
mkdir -p /dev/pts /dev/shm
mount -t devpts none /dev/pts
if $python_root/bin/python3 -IBS /token_check.py &&
   printf 'branch\\nbranch\\nreset\\n' | $python_root/bin/python3 -IBS /branches.py serve; then
    echo NETWORK_VM_PASS
fi
INIT
else
    echo "if $python_root/bin/python3 -B /check.py /server /bin/busybox ebpf; then echo NETWORK_VM_PASS; fi" >> "$root/guest"
fi
echo 'poweroff -f' >> "$root/guest"
cat > "$root/init" <<'INIT'
#!/bin/sh
# crun needs a mountable root for pivot_root, not the initial ramfs.
/bin/busybox mkdir /system
/bin/busybox mount -t tmpfs tmpfs /system
/bin/busybox cp -a /bin /etc /sys /proc /dev /tmp /run /nix /server /check.py /cluster.py /guest /*.ko /system/
if [ -f /bpf-token ]; then
    /bin/busybox cp -a /lib /lib64 /usr /linux-sandbox /bpf-token /libbpf.so.1 /connect4.bpf.o /branches.py /token_check.py /system/
fi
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
