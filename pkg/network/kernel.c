// SPDX-License-Identifier: Apache-2.0 OR GPL-2.0-only
// Public Linux UAPI layout, BTF map metadata and kernel helper bindings.
// The connection policy lives in connect4.ll.
#include <linux/bpf.h>
#include <bpf/bpf_helpers.h>

struct key {
    __u32 ip, port;
};
struct pool {
    __u32 size, ip[64], port[64];
};
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __uint(max_entries, 2048);
    __type(key, struct key);
    __type(value, struct pool);
} services SEC(".maps");

extern int redirect_tcp(struct bpf_sock_addr *, __u32);

SEC("cgroup/connect4")
int connect4(struct bpf_sock_addr *ctx) { return redirect_tcp(ctx, ctx->protocol); }

__attribute__((always_inline)) const struct pool *lookup_service(struct bpf_sock_addr *ctx) {
    struct key key = {ctx->user_ip4, ctx->user_port};
    return bpf_map_lookup_elem(&services, &key);
}

__attribute__((always_inline)) __u32 random_u32(void) { return bpf_get_prandom_u32(); }

__attribute__((always_inline)) void set_peer(struct bpf_sock_addr *ctx, __u32 ip, __u32 port) {
    ctx->user_ip4 = ip;
    ctx->user_port = port;
}

char bpf_license[] SEC("license") = "GPL";

#include <bpf/bpf_endian.h>
#include "pkg/policy/wire.h"

#define TABLE(name, kind, n, key_t, value_t)                                                                 \
    struct {                                                                                                 \
        __uint(type, kind);                                                                                  \
        __uint(max_entries, n);                                                                              \
        __type(key, key_t);                                                                                  \
        __type(value, value_t);                                                                              \
    } name SEC(".maps")

TABLE(identities, BPF_MAP_TYPE_HASH, 4096, __u64, __u32);
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __uint(max_entries, 262144);
    __uint(map_flags, BPF_F_NO_PREALLOC);
    __type(key, struct flow_key);
    __type(value, struct decision);
} permissions SEC(".maps");
TABLE(slot_cookie, BPF_MAP_TYPE_ARRAY, 256, __u32, __u64);
TABLE(enforcement, BPF_MAP_TYPE_ARRAY, 1, __u32, __u32);

static __always_inline int enabled(void) {
    __u32 zero = 0;
    __u32 *mode = bpf_map_lookup_elem(&enforcement, &zero);
    return mode ? *mode : UPDATING;
}

extern int policy_decide(struct bpf_sock_addr *, __u32, __u32, __u32, __u32);

// The launcher registers the kernel cookie in the Pod's own network
// namespace. A caller cannot choose its identity by binding a source IP.
__attribute__((always_inline)) int enforce(struct bpf_sock_addr *ctx) {
    int mode = enabled();
    if (mode == DISABLED) return 1;
    __u64 cookie = bpf_get_netns_cookie(ctx);
    __u32 *source = bpf_map_lookup_elem(&identities, &cookie);
    if (!source) return 0;
    __u32 ip = bpf_ntohl(ctx->user_ip4);
    if ((ip >> 24) == 127) return 1;
    if (mode != ACTIVE) return 0;
    return policy_decide(ctx, *source, ip, bpf_ntohs(ctx->user_port), ctx->protocol);
}

__attribute__((always_inline)) const struct decision *lookup_policy(struct flow_key *key) {
    return bpf_map_lookup_elem(&permissions, key);
}

__attribute__((always_inline)) void redirect_gateway(struct bpf_sock_addr *ctx, __u32 port) {
    set_peer(ctx, bpf_htonl(BRIDGE), port);
}

SEC("cgroup/sendmsg4")
int send4(struct bpf_sock_addr *ctx) { return enforce(ctx); }

// IPv4-mapped IPv6 sockets would otherwise skip the IPv4 connect hook.
SEC("cgroup/connect6")
int connect6(struct bpf_sock_addr *ctx) { return enabled() == DISABLED; }
SEC("cgroup/sendmsg6")
int send6(struct bpf_sock_addr *ctx) { return enabled() == DISABLED; }

// ICMP has no connect hook. Check echo requests against the same compiled
// identities and allow replies in the reverse direction. Reject IPv6 and
// other transports while policy is active.
SEC("cgroup_skb/egress")
int protocols(struct __sk_buff *skb) {
    if (!enabled()) return 1;
    if (skb->protocol != bpf_htons(0x0800)) return 0;
    __u8 proto;
    if (bpf_skb_load_bytes(skb, 9, &proto, 1)) return 0;
    if (proto == 6 || proto == 17) return 1;
    if (proto != 1 || enabled() != ACTIVE) return 0;
    __u32 ips[2];
    __u8 kind, v;
    if (bpf_skb_load_bytes(skb, 12, ips, 8) || bpf_skb_load_bytes(skb, 0, &v, 1) ||
        bpf_skb_load_bytes(skb, (v & 15) * 4, &kind, 1))
        return 0;
    if (kind != 0 && kind != 8) return 0;
    __u32 src = bpf_ntohl(ips[kind == 8 ? 0 : 1]), dst = bpf_ntohl(ips[kind == 8 ? 1 : 0]);
    if ((src & 0xffffff00) != POD_NET) return 0;
    struct flow_key key = {src & 255, dst, 0, 1};
    struct decision *d = bpf_map_lookup_elem(&permissions, &key);
    return d && d->action == DIRECT;
}
