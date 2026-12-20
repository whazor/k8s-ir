// SPDX-License-Identifier: Apache-2.0 OR GPL-2.0-only
#pragma once
/* Host order except the proxy port delivered to bpf_sock_addr. */
struct flow_key {
    unsigned int source, destination, port, protocol;
};
struct decision {
    unsigned int action, proxy;
};
enum { DROP, DIRECT, INSPECT };
enum { DISABLED, ACTIVE, UPDATING };
#define IPV6_FLOW 256u
#define POD_NET 0x0a2a0000u
#define BRIDGE (POD_NET + 1)
#define KUBE_API 0x0a2b0001u
