#define _GNU_SOURCE
#include "policy.h"
#include <event2/dns.h>
#include <fcntl.h>
#include <sched.h>
#include <unistd.h>
#include <time.h>

// No default route or general-purpose host proxy. Operators must opt in to
// individual destinations. A policy must independently grant the connection.
static int parent = -1;
static json_t *targets;
static struct evdns_base *resolver;
static struct event *expiry;
struct lease {
    char name[256], uid[80];
    unsigned src, ip;
    time_t expires;
};
static struct lease cache[1024];
static const char *uid(unsigned slot) { return str(get(get(pods[slot].doc, "metadata"), "uid")); }
static bool routable(uint32_t ip) {
    // Loopback, link-local (including metadata), multicast and cluster VIPs
    // are never external, even under an operator-provided catch-all prefix.
    return (ip >> 24) && (ip >> 24) != 127 && (ip >> 16) != 0xa9fe && ip < 0xe0000000 &&
           (ip >> 16) != 0xa2a && (ip >> 16) != 0xa2b;
}
static time_t now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec;
}
static void tick(evutil_socket_t fd, short events, void *arg) {
    bool changed = false;
    for (size_t i = 0; i < 1024; i++)
        if (cache[i].expires && cache[i].expires <= now()) {
            cache[i].expires = 0;
            changed = true;
        }
    if (changed && count) rebuild();
}
bool egress_init(void) {
    const char *config = getenv("K8S_IR_EGRESS");
    if (!config) return true;
    if (!eq(getenv("K8S_IR_NETWORK"), "ebpf")) return false;
    json_t *obj = json_loads(config, JSON_REJECT_DUPLICATES, NULL);
    targets = json_incref(get(obj, "targets"));
    if (!json_array_size(targets)) return false;
    size_t i, j;
    json_t *x, *v;
    each(i, x, targets) {
        struct in_addr a;
        const char *addr = str(get(x, "ip"));
        const char *cidr = str(get(x, "cidr"));
        if (!json_array_size(get(x, "ports")) || !!addr == !!cidr) return false;
        if (addr && (inet_pton(AF_INET, addr, &a) != 1 || !routable(ntohl(a.s_addr)))) return false;
        if (cidr && (!in_cidr(cidr, 0) || !str(get(obj, "resolver")))) return false;
        each(j, v,
             get(x, "ports")) if (json_integer_value(v) < 1 || json_integer_value(v) > 65535) return false;
    }
    const char *upstream = str(get(obj, "resolver"));
    if (upstream) {
        resolver = evdns_base_new(loop, 0);
        if (!resolver || evdns_base_nameserver_ip_add(resolver, upstream)) return false;
        expiry = event_new(loop, -1, EV_PERSIST, tick, NULL);
        if (!expiry || event_add(expiry, &(struct timeval){1, 0})) return false;
    }
    json_decref(obj);
    parent = open("/proc/self/ns/net", O_RDONLY | O_CLOEXEC);
    return parent >= 0;
}
int outbound(void) {
    if (parent < 0) return -1;
    int cluster = open("/proc/self/ns/net", O_RDONLY | O_CLOEXEC);
    if (cluster < 0) return -1;
    if (setns(parent, CLONE_NEWNET)) {
        close(cluster);
        return -1;
    }
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (setns(cluster, CLONE_NEWNET)) _exit(1);
    close(cluster);
    return fd;
}
bool egress_install(void) {
    size_t i, j;
    json_t *x, *p;
    each(i, x, targets) {
        const char *address = str(get(x, "ip"));
        if (address) {
            unsigned ip = ntohl(inet_addr(address));
            for (unsigned src = 2; src < 255; src++)
                if (pods[src].doc)
                    each(j, p, get(x, "ports")) if (!install((struct flow){src, ip, json_integer_value(p),
                                                                           6})) return false;
        } else {
            // A prefix bounds DNS-learned targets. Never expand a CIDR into
            // all of its addresses or give every Pod the same DNS identity.
            for (size_t n = 0; n < 1024; n++) {
                struct lease *l = &cache[n];
                if (l->expires <= now() || !eq(uid(l->src), l->uid) || !in_cidr(str(get(x, "cidr")), l->ip) ||
                    !may_resolve(l->src, l->name))
                    continue;
                each(j, p, get(x, "ports")) if (!install((struct flow){l->src, l->ip, json_integer_value(p),
                                                                       6})) return false;
            }
        }
    }
    return true;
}
bool learned(unsigned src, unsigned ip, json_t *domains) {
    for (size_t i = 0; i < 1024; i++) {
        struct lease *l = &cache[i];
        if (l->src == src && l->ip == ip && l->expires > now() && eq(uid(src), l->uid) &&
            match_domain(domains, l->name))
            return true;
    }
    return false;
}

bool dns_permitted(unsigned src, const char *name, int len, unsigned proto) {
    if (!count) return true;
    if (src >= 255 || len <= 0 || len > 254 || memchr(name, 0, len)) return false;
    char q[256];
    memcpy(q, name, len);
    q[len] = 0;
    if (q[len - 1] == '.') q[len - 1] = 0;
    return verdict((struct flow){src, BRIDGE, 53, proto, .dns = q}, &(struct tls){0}) == DIRECT;
}
struct query {
    struct evdns_server_request *req;
    struct lease who;
};
static void resolved(int result, char type, int n, int ttl, void *addresses, void *arg) {
    struct query *q = arg;
    struct lease *l = &q->who;
    int code = DNS_ERR_NOTEXIST;
    if (!result && type == DNS_IPv4_A && n > 0 && eq(uid(l->src), l->uid) && may_resolve(l->src, l->name) &&
        dns_permitted(l->src, l->name, strlen(l->name), 17)) {
        ttl = ttl > 300 ? 300 : ttl;
        for (int i = 0; i < n && ttl > 0; i++) {
            l->ip = ntohl(((uint32_t *)addresses)[i]);
            if (!routable(l->ip)) continue;
            l->expires = now() + ttl;
            for (size_t j = 0; j < 1024; j++)
                if (cache[j].expires <= now() ||
                    (cache[j].src == l->src && cache[j].ip == l->ip && !strcasecmp(cache[j].name, l->name))) {
                    cache[j] = *l;
                    break;
                }
        }
        code = (ttl > 0 && rebuild() && !evdns_server_request_add_a_reply(q->req, l->name, n, addresses, ttl))
                   ? 0
                   : DNS_ERR_SERVERFAILED;
    }
    evdns_server_request_respond(q->req, code);
    free(q);
}
bool dns_intercept(struct evdns_server_request *req, unsigned src, const char *name, int type) {
    if (!count) return false;
    if (!dns_permitted(src, name, strlen(name), 17)) {
        evdns_server_request_respond(req, DNS_ERR_REFUSED);
        return true;
    }
    // Never leak cluster search paths to an external nameserver.
    if (!resolver || type != 1 || !strchr(name, '.') || strcasestr(name, ".svc") ||
        strcasestr(name, ".cluster.local") || !uid(src))
        return false;
    if (!may_resolve(src, name)) return false;
    struct query *q = calloc(1, sizeof(*q));
    if (q) {
        q->req = req;
        q->who.src = src;
        snprintf(q->who.name, sizeof(q->who.name), "%s", name);
        snprintf(q->who.uid, sizeof(q->who.uid), "%s", uid(src));
        if (evdns_base_resolve_ipv4(resolver, name, DNS_QUERY_NO_SEARCH, resolved, q)) return true;
        free(q);
    }
    evdns_server_request_respond(req, DNS_ERR_SERVERFAILED);
    return true;
}
