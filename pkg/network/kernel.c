// SPDX-License-Identifier: Apache-2.0 OR GPL-2.0-only
// Public Linux UAPI layout, BTF map metadata and kernel helper bindings.
// The IPv4 TCP redirect and policy lookup live in connect4.ll.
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
    __uint(max_entries, 4096);
    __type(key, struct key);
    __type(value, struct pool);
} services SEC(".maps");

extern int redirect_tcp(struct bpf_sock_addr *, __u32);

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
#include "../policy/wire.h"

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

// Service keys use a compact IPv4 slot encoding for both families. The
// upper bits of port are flags, never copied to the socket address.
#define UDP_FLAG (1u << 16)
#define V6_FLAG (1u << 17)
#define SERVICE_NET 0x0a2b0000u
struct peer_key {
    __u64 socket;
    __u32 ip, port;
};
struct reply_key {
    __u64 server, client;
    __u32 sport, dport;
};
TABLE(reverse_udp, BPF_MAP_TYPE_LRU_HASH, 16384, struct peer_key, struct key);
TABLE(replies, BPF_MAP_TYPE_LRU_HASH, 16384, struct reply_key, __u64);

static __always_inline __u32 compact6(struct bpf_sock_addr *ctx) {
    __u32 prefix = bpf_ntohl(ctx->user_ip6[0]), tail = bpf_ntohl(ctx->user_ip6[3]);
    if (ctx->user_ip6[1] || ctx->user_ip6[2] || tail > 255) return 0;
    if (prefix == 0xfd420000) return POD_NET + tail;
    if (prefix == 0xfd430000) return SERVICE_NET + tail;
    return 0;
}
static __always_inline void set6(struct bpf_sock_addr *ctx, __u32 prefix, __u32 ip, __u32 port) {
    ctx->user_ip6[0] = bpf_htonl(prefix);
    ctx->user_ip6[3] = bpf_htonl(ip & 255);
    ctx->user_port = port;
}

// A received datagram opens only its reverse tuple, for 30 seconds. Bind
// both ends to namespace cookies so slot reuse cannot inherit a reply grant.
static __always_inline int reply_path(struct bpf_sock_addr *ctx, __u32 ip, int v6, int received) {
    if ((ip & 0xffffff00) != POD_NET || !ctx->sk) return 0;
    __u32 slot = ip & 255;
    __u64 *other = bpf_map_lookup_elem(&slot_cookie, &slot);
    if (!other || !*other) return 0;
    struct reply_key key = {bpf_get_netns_cookie(ctx), *other, ctx->sk->src_port,
                            ctx->user_port | (v6 ? V6_FLAG : 0)};
    __u64 now = bpf_ktime_get_ns();
    if (received) {
        bpf_map_update_elem(&replies, &key, &now, BPF_ANY);
        return 1;
    }
    __u64 *last = bpf_map_lookup_elem(&replies, &key);
    return last && now - *last < 30000000000ULL;
}

static __always_inline int redirect(struct bpf_sock_addr *ctx, int v6) {
    __u32 ip = v6 ? compact6(ctx) : bpf_ntohl(ctx->user_ip4);
    int udp = ctx->protocol == 17;
    // Dual-stack TCP clients can reach an IPv4 Service through connect6.
    // Keep mapped addresses denied under policy, as for other non-Pod IPv6 addresses.
    int mapped = v6 && ctx->protocol == 6 && !ctx->user_ip6[0] && !ctx->user_ip6[1] &&
                 ctx->user_ip6[2] == bpf_htonl(0xffff);
    if (mapped) {
        if (enabled()) return 0;
        ip = bpf_ntohl(ctx->user_ip6[3]);
    }
    if (!ip && v6) {
        // Only ::1 is local. In particular do not admit IPv4-mapped
        // addresses through a second, unchecked path under enforcement.
        return !enabled() || (!ctx->user_ip6[0] && !ctx->user_ip6[1] &&
                              !ctx->user_ip6[2] && ctx->user_ip6[3] == bpf_htonl(1));
    }
    // A socket can alternate between a VIP and its backend directly.
    // Only the most recent destination for that peer can identify replies.
    if (udp && (ip & 0xffffff00) == POD_NET) {
        struct peer_key peer = {bpf_get_socket_cookie(ctx), ip, ctx->user_port};
        bpf_map_delete_elem(&reverse_udp, &peer);
    }
    if ((ip & 0xffffff00) == SERVICE_NET && ip != KUBE_API && (udp || ctx->protocol == 6)) {
        struct key key = {bpf_htonl(ip), ctx->user_port | (udp ? UDP_FLAG : 0) | (v6 && !mapped ? V6_FLAG : 0)};
        struct pool *pool = bpf_map_lookup_elem(&services, &key);
        if (!pool || !pool->size) return 0;
        __u64 cookie = bpf_get_socket_cookie(ctx);
        unsigned i = ((udp ? (__u32)cookie : bpf_get_prandom_u32()) % pool->size) & 63;
        __u32 backend = pool->ip[i], port = pool->port[i];
        ip = bpf_ntohl(backend);
        if (udp) {
            struct peer_key peer = {cookie, ip, port};
            struct key vip = {key.ip, ctx->user_port};
            if (bpf_map_update_elem(&reverse_udp, &peer, &vip, BPF_ANY)) return 0;
        }
        if (mapped) {
            ctx->user_ip6[3] = backend;
            ctx->user_port = port;
        } else if (v6) set6(ctx, 0xfd420000, ip, port);
        else set_peer(ctx, backend, port);
    }
    int mode = enabled();
    if (!mode) return 1;
    if (mapped) return 0;
    if (mode == ACTIVE && udp && reply_path(ctx, ip, v6, 0)) return 1;
    if (!v6) return enforce(ctx);
    if (mode != ACTIVE || (ip & 0xffffff00) != POD_NET || ip <= BRIDGE) return 0;
    __u64 cookie = bpf_get_netns_cookie(ctx);
    __u32 *source = bpf_map_lookup_elem(&identities, &cookie);
    if (!source) return 0;
    struct flow_key key = {*source, ip, bpf_ntohs(ctx->user_port), ctx->protocol | IPV6_FLOW};
    struct decision *d = bpf_map_lookup_elem(&permissions, &key);
    if (!d) {
        key.port = 0;
        d = bpf_map_lookup_elem(&permissions, &key);
    }
    return d && d->action == DIRECT;
}

static __always_inline int receive(struct bpf_sock_addr *ctx, int v6) {
    __u32 ip = v6 ? compact6(ctx) : bpf_ntohl(ctx->user_ip4);
    if ((ip & 0xffffff00) != POD_NET) return 1;
    if (enabled() == ACTIVE) reply_path(ctx, ip, v6, 1);
    struct peer_key peer = {bpf_get_socket_cookie(ctx), ip, ctx->user_port};
    struct key *vip = bpf_map_lookup_elem(&reverse_udp, &peer);
    if (vip) {
        if (v6) set6(ctx, 0xfd430000, bpf_ntohl(vip->ip), vip->port);
        else set_peer(ctx, vip->ip, vip->port);
    }
    return 1;
}

SEC("cgroup/connect4")
int connect4(struct bpf_sock_addr *ctx) {
    if (ctx->protocol == 17) return redirect(ctx, 0);
    return redirect_tcp(ctx, ctx->protocol);
}
SEC("cgroup/sendmsg4")
int send4(struct bpf_sock_addr *ctx) { return redirect(ctx, 0); }
SEC("cgroup/connect6")
int connect6(struct bpf_sock_addr *ctx) { return redirect(ctx, 1); }
SEC("cgroup/sendmsg6")
int send6(struct bpf_sock_addr *ctx) { return redirect(ctx, 1); }
SEC("cgroup/recvmsg4")
int recv4(struct bpf_sock_addr *ctx) { return receive(ctx, 0); }
SEC("cgroup/recvmsg6")
int recv6(struct bpf_sock_addr *ctx) { return receive(ctx, 1); }

// ICMP has no connect hook. Check echo requests against the same compiled
// identities and allow replies in the reverse direction. Reject other
// transports while policy is active.
SEC("cgroup_skb/egress")
int protocols(struct __sk_buff *skb) {
    if (!enabled()) return 1;
    __u8 proto;
    if (skb->protocol == bpf_htons(0x86dd)) {
        if (bpf_skb_load_bytes(skb, 6, &proto, 1)) return 0;
        if (proto == 6 || proto == 17) return 1;
        __u8 kind;
        return proto == 58 && !bpf_skb_load_bytes(skb, 40, &kind, 1) && (kind == 135 || kind == 136);
    }
    if (skb->protocol != bpf_htons(0x0800)) return 0;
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
