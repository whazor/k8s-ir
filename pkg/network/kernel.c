// Public Linux UAPI layout, BTF map metadata and kernel helper bindings.
// The connection policy lives in connect4.ll.
#include <linux/bpf.h>
#include <bpf/bpf_helpers.h>

struct key { __u32 ip, port; };
struct pool { __u32 size, ip[64], port[64]; };
struct {
    __uint(type, BPF_MAP_TYPE_HASH);
    __uint(max_entries, 2048);
    __type(key, struct key);
    __type(value, struct pool);
} services SEC(".maps");

extern int redirect_tcp(struct bpf_sock_addr *, __u32);

SEC("cgroup/connect4")
int connect4(struct bpf_sock_addr *ctx) {
    return redirect_tcp(ctx, ctx->protocol);
}

__attribute__((always_inline))
const struct pool *lookup_service(struct bpf_sock_addr *ctx) {
    struct key key = {ctx->user_ip4, ctx->user_port};
    return bpf_map_lookup_elem(&services, &key);
}

__attribute__((always_inline))
__u32 random_u32(void) {
    return bpf_get_prandom_u32();
}

__attribute__((always_inline))
void set_peer(struct bpf_sock_addr *ctx, __u32 ip, __u32 port) {
    ctx->user_ip4 = ip;
    ctx->user_port = port;
}

char bpf_license[] SEC("license") = "GPL";
