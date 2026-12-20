#include "policy.h"
#include <regex.h>

static const char *label(struct endpoint p, const char *k) {
    if (!strncmp(k, "k8s:", 4)) k += 4;
    if (!strncmp(k, "any:", 4)) k += 4;
    if (!strcmp(k, "io.kubernetes.pod.namespace")) return p.ns;
    if (!strcmp(k, "io.cilium.k8s.policy.cluster")) return "default";
    if (!strcmp(k, "io.cilium.k8s.policy.serviceaccount"))
        return str(get(get(p.doc, "spec"), "serviceAccountName")) ?: "default";
    const char prefix[] = "io.cilium.k8s.namespace.labels.";
    if (!strncmp(k, prefix, sizeof(prefix) - 1)) return str(get(p.nslabels, k + sizeof(prefix) - 1));
    return str(get(p.labels, k));
}
static bool namespace_key(const char *k) {
    if (!strncmp(k, "k8s:", 4)) k += 4;
    if (!strncmp(k, "any:", 4)) k += 4;
    return !strcmp(k, "io.kubernetes.pod.namespace") ||
           !strncmp(k, "io.cilium.k8s.namespace.labels.", sizeof("io.cilium.k8s.namespace.labels.") - 1);
}
static bool selects(json_t *s, struct endpoint p, const char *ns) {
    if (!p.ns) return false;
    bool scope = !*ns || !strcmp(p.ns, ns);
    const char *k;
    json_t *v, *x;
    size_t i, j;
    json_object_foreach(get(s, "matchLabels"), k, v) {
        scope |= namespace_key(k);
        const char *actual = label(p, k);
        if (!eq(actual, str(v))) return false;
    }
    each(i, x, get(s, "matchExpressions")) {
        k = str(get(x, "key"));
        scope |= namespace_key(k);
        const char *actual = label(p, k), *op = str(get(x, "operator"));
        bool present = false;
        each(j, v, get(x, "values")) if (eq(actual, str(v))) present = true;
        if ((eq(op, "Exists") && !actual) || (eq(op, "DoesNotExist") && actual) ||
            (eq(op, "In") && !present) || (eq(op, "NotIn") && present))
            return false;
    }
    return scope;
}

bool may_resolve(unsigned src, const char *name) {
    struct endpoint target = pods[src];
    if (!target.ns) return false;
    for (size_t i = 0; i < count; i++) {
        struct rule r = rules[i];
        if (r.kubernetes) continue;
        if ((*r.ns && strcmp(r.ns, target.ns)) || !selects(get(r.spec, "endpointSelector"), target, ""))
            continue;
        size_t j;
        json_t *e;
        each(j, e, get(r.spec, "egress")) if (match_domain(get(e, "toFQDNs"), name)) return true;
    }
    return false;
}

// A wildcard spans a DNS label, never a dot. The single '*' pattern is
// the explicit all-names rule used by Cilium's DNS proxy.
bool match_domain(json_t *list, const char *name) {
    size_t i;
    json_t *x;
    each(i, x, list) {
        const char *s = name, *pat = str(get(x, "matchName")) ?: str(get(x, "matchPattern"));
        if (!strcmp(pat, "*")) return true;
        const char *star = NULL, *retry = NULL;
        while (*s) {
            if (*pat == '*') {
                star = ++pat;
                retry = s;
            } else if (*pat && !strncasecmp(s, pat, 1)) {
                s++;
                pat++;
            } else if (star && *retry && *retry != '.') {
                s = ++retry;
                pat = star;
            } else
                break;
        }
        while (*pat == '*')
            pat++;
        if (!*s && (!*pat || !strcmp(pat, "."))) return true;
    }
    return false;
}

bool in_cidr(const char *cidr, uint32_t ip) {
    char address[16];
    unsigned bits;
    char extra;
    if (!cidr || sscanf(cidr, "%15[0-9.]/%2u%c", address, &bits, &extra) != 2 || bits > 32) return false;
    struct in_addr net;
    if (inet_pton(AF_INET, address, &net) != 1) return false;
    return !ip || !bits || !((ntohl(net.s_addr) ^ ip) >> (32 - bits));
}
static bool peer(json_t *r, bool in, struct flow f, const char *ns) {
    json_t *eps = get(r, in ? "fromEndpoints" : "toEndpoints"),
           *entities = get(r, in ? "fromEntities" : "toEntities");
    unsigned ip = in ? POD_NET + f.src : f.ip;
    bool local = ip > POD_NET && ip < POD_NET + 255;
    bool api = ip == KUBE_API || (ip == BRIDGE && f.port == 443);
    size_t i, j;
    json_t *x, *ex;
    if (get(r, "toNodes")) {
        // Only the single local node is addressable in this network.
        if (ip != BRIDGE) return false;
        json_t *labels = json_pack("{s:s}", "kubernetes.io/hostname", "local");
        struct endpoint node = {.labels = labels, .ns = ""};
        bool ok = false;
        each(i, x, get(r, "toNodes")) if (selects(x, node, "")) ok = true;
        json_decref(labels);
        return ok;
    }
    if (get(r, "toServices")) {
        if (!local) return false;
        struct endpoint backend = pods[ip & 255];
        each(i, x, get(r, "toServices")) {
            json_t *svc = get(x, "k8sService");
            if (!eq(backend.ns, str(get(svc, "namespace")))) continue;
            each(j, ex, backend.services) if (eq(str(ex), str(get(svc, "serviceName")))) return true;
        }
        return false;
    }
    if (eps) {
        if (!local || api) return false;
        each(i, x, eps) if (selects(x, pods[ip & 255], ns)) return true;
        return false;
    }
    if (entities) {
        each(i, x, entities) if (eq(str(x), "all") || (eq(str(x), "cluster") && (local || api)) ||
                                 (eq(str(x), "world") && !local && !api) ||
                                 (eq(str(x), "host") && ip == BRIDGE) ||
                                 (eq(str(x), "kube-apiserver") && api)) return true;
        return false;
    }
    if (get(r, "toFQDNs")) return !local && !api && learned(f.src, ip, get(r, "toFQDNs"));
    if (!get(r, "toCIDR") && !get(r, "toCIDRSet")) return true;
    if (local || api) return false;
    each(i, x, get(r, "toCIDR")) if (in_cidr(str(x), ip)) return true;
    each(i, x, get(r, "toCIDRSet")) {
        bool ok = in_cidr(str(get(x, "cidr")), ip);
        each(j, ex, get(x, "except")) if (in_cidr(str(ex), ip)) ok = false;
        if (ok) return true;
    }
    return false;
}

static bool matches(const char *pattern, const char *s) {
    if (!pattern) return true;
    regex_t rx;
    if (regcomp(&rx, pattern, REG_EXTENDED)) return false;
    regmatch_t m;
    bool ok = !regexec(&rx, s, 1, &m, 0) && m.rm_so == 0 && m.rm_eo == (regoff_t)strlen(s);
    regfree(&rx);
    return ok;
}
static bool http_allowed(json_t *http, struct flow f) {
    if (!f.method) return true;
    size_t i, j;
    json_t *x, *h;
    each(i, x, http) {
        if (!matches(str(get(x, "method")), f.method) || !matches(str(get(x, "path")), f.path)) continue;
        bool ok = true;
        each(j, h, get(x, "headers")) {
            const char *key = str(h), *v = strchr(key, ':');
            char *k = strndup(key, v - key);
            const char *actual = k ? evhttp_find_header(f.headers, k) : NULL;
            free(k);
            do {
                v++;
            } while (*v == ' ');
            if (!eq(actual, v)) ok = false;
        }
        if (ok) return true;
    }
    return false;
}
static bool port_match(json_t *p, struct flow f) {
    size_t i;
    json_t *x;
    each(i, x, get(p, "ports")) {
        const char *proto = str(get(x, "protocol"));
        if (atoi(str(get(x, "port"))) == f.port &&
            (!proto || eq(proto, "ANY") || eq(proto, f.proto == 6 ? "TCP" : "UDP")))
            return true;
    }
    return false;
}

static int direction(struct flow f, bool in, struct tls *tls) {
    struct endpoint target = pods[in ? f.ip & 255 : f.src];
    if (!target.ns) return DROP;
    const char *side = in ? "ingress" : "egress", *negative = in ? "ingressDeny" : "egressDeny";
    bool isolated = false, direct = false, inspect = false, accepted = false;
    for (size_t n = 0; n < count; n++) {
        struct rule rule = rules[n];
        if (rule.kubernetes) {
            direct |= network_grant(rule, f, in, &isolated);
            continue;
        }
        json_t *s = rule.spec, *r, *p;
        if ((*rule.ns && strcmp(rule.ns, target.ns)) || !selects(get(s, "endpointSelector"), target, ""))
            continue;
        if ((get(s, side) || get(s, negative)) && !json_is_false(get(get(s, "enableDefaultDeny"), side)))
            isolated = true;
        for (int deny = 0; deny < 2; deny++) {
            size_t i, j;
            each(i, r, get(s, deny ? negative : side)) {
                if (!json_object_size(r) || !peer(r, in, f, rule.ns)) continue;
                if ((get(r, "icmps") && f.proto != 1) || (get(r, "toPorts") && f.proto == 1)) continue;
                if (!get(r, "toPorts")) {
                    if (deny) return DROP;
                    direct = true;
                }
                each(j, p, get(r, "toPorts")) {
                    if (!port_match(p, f)) continue;
                    if (deny) return DROP;
                    json_t *l7 = get(p, "rules"), *http = get(l7, "http"), *dns = get(l7, "dns");
                    if (http) {
                        inspect = true;
                        json_t *term = get(get(p, "terminatingTLS"), "secret");
                        if (term) {
                            struct tls t = {str(get(term, "namespace")) ?: rule.ns, str(get(term, "name")),
                                            str(get(get(get(p, "originatingTLS"), "secret"), "name"))};
                            if (tls->cert &&
                                (strcmp(t.cert, tls->cert) || strcmp(t.ns, tls->ns) || strcmp(t.ca, tls->ca)))
                                return DROP;
                            *tls = t;
                        }
                        accepted |= http_allowed(http, f);
                    } else if (dns) {
                        if (f.ip == BRIDGE && (!f.dns || match_domain(dns, f.dns)))
                            direct = true;
                        else
                            inspect = true;
                    } else
                        direct = true;
                }
            }
        }
    }
    if (direct) return DIRECT;
    if (inspect) return accepted ? INSPECT : DROP;
    return isolated || (!in && (f.ip & 0xffffff00) != POD_NET && f.ip != KUBE_API) ? DROP : DIRECT;
}

int verdict(struct flow f, struct tls *tls) {
    int out = direction(f, false, tls);
    if (!out) return DROP;
    if (f.ip <= BRIDGE || f.ip >= POD_NET + 255) return out;
    int in = direction(f, true, tls);
    return !in ? DROP : (in == INSPECT || out == INSPECT) ? INSPECT : DIRECT;
}
