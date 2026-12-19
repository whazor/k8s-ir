#!/bin/sh
export PATH=/sbin:/bin:/usr/sbin:/usr/bin HOME=/root GOMAXPROCS=2
/bin/busybox --install -s /bin
mount -t devtmpfs dev /dev
mount -t proc proc /proc
mount -t sysfs sys /sys
mount -t cgroup2 none /sys/fs/cgroup
mount -t tmpfs none /run
mkdir -p /dev/pts /dev/shm /var/log /etc/rancher/k3s /opt/cni/bin /etc/cni/net.d /exchange
ln -s /run /var/run
mount -t devpts devpts /dev/pts
mount -t tmpfs tmpfs /dev/shm
ln -sf /proc/self/mounts /etc/mtab
ln -sf /proc/self/fd /dev/fd
mount --make-rshared /
echo root:x:0:0:root:/root:/bin/sh > /etc/passwd
echo root:x:0: > /etc/group
echo '127.0.0.1 localhost' >/etc/hosts
echo '192.168.9.9 lab' >>/etc/hosts
echo nameserver 127.0.0.1 >/etc/resolv.conf
hostname lab
cat /proc/sys/kernel/random/uuid | tr -d - >/etc/machine-id
for module in overlay br_netfilter veth dummy nf_conntrack xt_MASQUERADE nft_compat nf_tables xt_socket xt_TPROXY sch_ingress cls_bpf; do
    /sbin/modprobe "$module" || echo "module failed: $module"
done
ip link set lo up
ip link add lab0 type dummy
ip link set lab0 up
ip addr add 192.168.9.9/24 dev lab0
ip route add default via 192.168.9.1 dev lab0
echo 1 >/proc/sys/net/ipv4/ip_forward
export TEST_TMPDIR=/tmp KUBECONFIG=/etc/rancher/k3s/k3s.yaml
setup_cilium() {
    k3s server --node-ip=192.168.9.9 --advertise-address=192.168.9.9 --flannel-backend=none \
        --disable-kube-proxy --disable-network-policy --prefer-bundled-bin \
        --pause-image=registry.k8s.io/pause:3.10.1 --disable=traefik,servicelb,coredns,metrics-server,local-storage \
        --kubelet-arg=cgroup-driver=cgroupfs >/tmp/k3s.log 2>&1 &
    pid=$!
    for i in $(seq 1 60); do
        if [ -e "$KUBECONFIG" ] && kubectl get --raw=/readyz 2>/dev/null | grep -q '^ok'; then break; fi
        kill -0 "$pid" 2>/dev/null || return 1
        sleep 1
    done
    kubectl create -f /install.yaml >/tmp/install.log || return 1
    kubectl -n kube-system rollout status ds/cilium --timeout=100s || return 1
    kubectl -n kube-system rollout status ds/cilium-envoy --timeout=60s || return 1
    kubectl wait node/lab --for=condition=Ready --timeout=45s || return 1
    kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status --brief || return 1
}
if grep -qw bench=cilium /proc/cmdline; then
    echo Starting-Cilium
    if setup_cilium && python3 -Bu /run.py cilium; then
        echo BENCH_PASS
    else
        kubectl get nodes
        kubectl get pods -A -o wide
        kubectl logs -l app=client --tail=10
        kubectl logs echo --tail=10
        kubectl get events -A --sort-by=.metadata.creationTimestamp | tail -15 | cut -c1-250
        kubectl -n kube-system logs ds/cilium -c cilium-agent --tail=15 |cut -c1-270
        tail -10 /tmp/k3s.log|cut -c1-280
    fi
else
    echo Starting-IR
    export K8S_IR_NETWORK=ebpf K8S_IR_CGROUP=/sys/fs/cgroup/k8s-ir
    mkdir "$K8S_IR_CGROUP"
    if python3 -Bu /run.py ir; then echo BENCH_PASS; fi
fi
poweroff -f
