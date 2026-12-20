#include "policy.h"
#include <ctype.h>

// Compare whole octets and the remaining prefix bits in network order.
struct prefix {
    unsigned char bytes[16];
    unsigned bits;
    bool ipv6;
};
static bool parse(const char *text, struct prefix *p) {
    if (!text) return false;
    const char *slash = strchr(text, '/');
    char ip[INET6_ADDRSTRLEN];
    if (!slash || slash == text || slash - text >= sizeof(ip) || !isdigit(slash[1])) return false;
    memcpy(ip, text, slash - text);
    ip[slash - text] = 0;
    p->ipv6 = strchr(ip, ':') != NULL;
    char *end;
    unsigned long bits = strtoul(slash + 1, &end, 10);
    if (*end || bits > (p->ipv6 ? 128 : 32)) return false;
    p->bits = bits;
    return inet_pton(p->ipv6 ? AF_INET6 : AF_INET, ip, p->bytes) == 1;
}
static bool contains(struct prefix p, const unsigned char *addr) {
    unsigned n = p.bits / 8, rem = p.bits % 8;
    return !memcmp(p.bytes, addr, n) && (!rem || !((p.bytes[n] ^ addr[n]) >> (8 - rem)));
}
static bool valid_peer(json_t *peer) {
    if (!fields(peer, "podSelector namespaceSelector ipBlock") || !json_object_size(peer)) return false;
    json_t *block = get(peer, "ipBlock"), *pod = get(peer, "podSelector"),
           *ns = get(peer, "namespaceSelector");
    if (!block) return (!pod || selector(pod)) && (!ns || selector(ns));
    struct prefix parent, child;
    json_t *except = get(block, "except"), *v;
    if (pod || ns || !fields(block, "cidr except") || !parse(str(get(block, "cidr")), &parent) ||
        (except && !json_is_array(except)))
        return false;
    size_t i;
    each(i, v, except) if (!parse(str(v), &child) || child.ipv6 != parent.ipv6 || child.bits <= parent.bits ||
                           !contains(parent, child.bytes)) return false;
    return true;
}

static bool valid_port(json_t *p) {
    if (!fields(p, "protocol port endPort")) return false;
    json_t *proto = get(p, "protocol"), *port = get(p, "port"), *end = get(p, "endPort");
    if (proto && !eq(str(proto), "TCP") && !eq(str(proto), "UDP")) return false;
    if (!port) return !end;
    if (json_is_string(port)) {
        const char *s = str(port);
        if (end || !*s || strlen(s) > 15 || *s == '-' || s[strlen(s) - 1] == '-' || strstr(s, "--"))
            return false;
        bool letter = false;
        for (; *s; s++) {
            if (*s >= 'a' && *s <= 'z')
                letter = true;
            else if (!isdigit(*s) && *s != '-')
                return false;
        }
        return letter;
    }
    json_int_t lo = json_integer_value(port), hi = end ? json_integer_value(end) : lo;
    return lo >= 1 && hi >= lo && hi <= 65535 && hi - lo < 256;
}

bool valid_network_policy(json_t *spec) {
    if (!fields(spec, "podSelector policyTypes ingress egress") || !selector(get(spec, "podSelector")))
        return false;
    json_t *types = get(spec, "policyTypes"), *type, *rule, *v;
    if (types && (!json_is_array(types) || json_array_size(types) > 2)) return false;
    size_t i, j;
    unsigned seen = 0;
    each(i, type, types) {
        unsigned bit = eq(str(type), "Ingress") ? 1 : eq(str(type), "Egress") ? 2 : 0;
        if (!bit || (seen & bit)) return false;
        seen |= bit;
    }
    for (int in = 0; in < 2; in++) {
        json_t *list = get(spec, in ? "ingress" : "egress");
        if (list && !json_is_array(list)) return false;
        each(i, rule, list) {
            if (!fields(rule, in ? "from ports" : "to ports")) return false;
            json_t *peers = get(rule, in ? "from" : "to"), *ports = get(rule, "ports");
            if ((peers && !json_is_array(peers)) || (ports && !json_is_array(ports))) return false;
            each(j, v, peers) if (!valid_peer(v)) return false;
            each(j, v, ports) if (!valid_port(v)) return false;
        }
    }
    return true;
}

// Kubernetes label keys are literal, unlike Cilium identity labels.
static const char *value(json_t *labels, const char *key, const char *ns) {
    if (ns && eq(key, "kubernetes.io/metadata.name")) return ns;
    return str(get(labels, key));
}
static bool matches(json_t *sel, json_t *labels, const char *ns) {
    const char *key;
    json_t *v, *x;
    size_t i, j;
    json_object_foreach(get(sel, "matchLabels"), key,
                        v) if (!eq(str(v), value(labels, key, ns))) return false;
    each(i, x, get(sel, "matchExpressions")) {
        const char *actual = value(labels, str(get(x, "key")), ns), *op = str(get(x, "operator"));
        bool found = false;
        each(j, v, get(x, "values")) if (eq(actual, str(v))) found = true;
        if ((eq(op, "Exists") && !actual) || (eq(op, "DoesNotExist") && actual) || (eq(op, "In") && !found) ||
            (eq(op, "NotIn") && found))
            return false;
    }
    return true;
}
static bool covers(const char *cidr, unsigned ip, bool ipv6) {
    struct prefix p;
    if (!parse(cidr, &p) || p.ipv6 != ipv6) return false;
    uint32_t v4 = htonl(ip);
    unsigned char v6[16] = {0xfd, 0x42, [15] = ip & 255};
    return contains(p, ipv6 ? v6 : (unsigned char *)&v4);
}
static bool peer_matches(json_t *peer, const char *ns, unsigned ip, bool ipv6, unsigned port) {
    json_t *block = get(peer, "ipBlock"), *sel = get(peer, "namespaceSelector"), *v;
    if (block) {
        if (!covers(str(get(block, "cidr")), ip, ipv6)) return false;
        size_t i;
        each(i, v, get(block, "except")) if (covers(str(v), ip, ipv6)) return false;
        return true;
    }
    // Only the DNS listener on the shared bridge has a synthetic Pod identity.
    if ((ip & 0xffffff00) != POD_NET || (ip == BRIDGE && port != 53)) return false;
    struct endpoint p = pods[ip & 255];
    return p.ns && (sel ? matches(sel, p.nslabels, p.ns) : eq(ns, p.ns)) &&
           matches(get(peer, "podSelector"), p.labels, NULL);
}
static bool port_matches(json_t *p, struct flow f) {
    const char *proto = str(get(p, "protocol")) ?: "TCP";
    if (f.proto != (eq(proto, "TCP") ? 6 : 17)) return false;
    json_t *port = get(p, "port");
    if (!port) return true;
    if (json_is_integer(port)) {
        unsigned lo = json_integer_value(port), hi = json_integer_value(get(p, "endPort")) ?: lo;
        return f.port >= lo && f.port <= hi;
    }
    if ((f.ip & 0xffffff00) != POD_NET) return false;
    size_t i, j;
    json_t *c, *v;
    each(i, c, get(get(pods[f.ip & 255].doc, "spec"), "containers"))
        each(j, v, get(c, "ports")) if (eq(str(port), str(get(v, "name"))) &&
                                        eq(proto, str(get(v, "protocol")) ?: "TCP") &&
                                        f.port == json_integer_value(get(v, "containerPort"))) return true;
    return false;
}

bool network_grant(struct rule policy, struct flow f, bool in, bool *isolated) {
    struct endpoint target = pods[in ? f.ip & 255 : f.src];
    json_t *s = policy.spec, *types = get(s, "policyTypes"), *x, *v;
    if (!eq(target.ns, policy.ns) || !matches(get(s, "podSelector"), target.labels, NULL)) return false;
    bool enabled = !json_array_size(types) && (in || json_array_size(get(s, "egress")));
    size_t i, j;
    each(i, x, types) if (eq(str(x), in ? "Ingress" : "Egress")) enabled = true;
    if (!enabled) return false;
    *isolated = true;
    if (f.ip == POD_NET + f.src) return true;
    each(i, x, get(s, in ? "ingress" : "egress")) {
        json_t *peers = get(x, in ? "from" : "to"), *ports = get(x, "ports");
        bool match = !json_array_size(peers);
        each(j, v, peers) if (peer_matches(v, policy.ns, in ? POD_NET + f.src : f.ip, f.ipv6, f.port)) match =
            true;
        if (!match) continue;
        if (!json_array_size(ports)) return true;
        each(j, v, ports) if (port_matches(v, f)) return true;
    }
    return false;
}
