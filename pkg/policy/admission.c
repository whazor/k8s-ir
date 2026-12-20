#include "policy.h"
#include <regex.h>
#include <ctype.h>

// Reject unsupported constructs. Ignoring a single selector, exception or
// L7 predicate could widen access even if the rest of the policy is valid.
bool fields(json_t *obj, const char *list) {
    if (!json_is_object(obj)) return false;
    const char *k;
    json_t *v;
    json_object_foreach(obj, k, v) {
        size_t n = strlen(k);
        const char *p = list;
        while (*p && (strncmp(p, k, n) || (p[n] && p[n] != ' '))) {
            p = strchr(p, ' ');
            if (!p) return false;
            p++;
        }
        if (!*p || !n) return false;
    }
    return true;
}
static bool array(json_t *a) { return !a || json_array_size(a) > 0; }
static bool text(json_t *v) { return json_is_string(v) && json_string_length(v) > 0; }
bool selector(json_t *s) {
    if (!fields(s, "matchLabels matchExpressions")) return false;
    json_t *labels = get(s, "matchLabels"), *expr = get(s, "matchExpressions"), *x, *v;
    if ((labels && !json_is_object(labels)) || (expr && !json_is_array(expr))) return false;
    const char *k;
    size_t i, j;
    json_object_foreach(labels, k, v) if (!*k || !json_is_string(v)) return false;
    each(i, x, expr) {
        const char *op = str(get(x, "operator"));
        if (!fields(x, "key operator values") || !text(get(x, "key"))) return false;
        json_t *values = get(x, "values");
        if (eq(op, "In") || eq(op, "NotIn")) {
            if (!json_array_size(values)) return false;
            each(j, v, values) if (!json_is_string(v)) return false;
        } else if ((!eq(op, "Exists") && !eq(op, "DoesNotExist")) || json_array_size(values))
            return false;
    }
    return true;
}
static bool domains(json_t *a) {
    size_t i;
    json_t *v;
    if (!array(a)) return false;
    each(i, v, a) {
        if (!fields(v, "matchName matchPattern") || json_object_size(v) != 1) return false;
        const char *name = str(get(v, "matchName")), *pattern = str(get(v, "matchPattern"));
        const char *s = name ? name : pattern;
        if (!s || !*s || strlen(s) > 254 || (name && strchr(name, '*'))) return false;
        for (; *s; s++)
            if (!isalnum((unsigned char)*s) && !strchr("-_.*", *s)) return false;
    }
    return true;
}
static bool expression(json_t *s) {
    if (!s) return true;
    if (!text(s) || json_string_length(s) > 256) return false;
    regex_t rx;
    if (regcomp(&rx, str(s), REG_EXTENDED)) return false;
    regfree(&rx);
    return true;
}
static bool secret(json_t *v, const char *ns) {
    json_t *s = get(v, "secret");
    return fields(v, "secret") && fields(s, "name namespace") && text(get(s, "name")) &&
           (get(s, "namespace") ? text(get(s, "namespace")) && (!*ns || eq(ns, str(get(s, "namespace"))))
                                : *ns);
}
static bool ports(json_t *p, const char *ns, bool deny) {
    if (!fields(p, "ports rules terminatingTLS originatingTLS")) return false;
    json_t *rs = get(p, "rules"), *http = get(rs, "http"), *dns = get(rs, "dns");
    json_t *term = get(p, "terminatingTLS"), *orig = get(p, "originatingTLS");
    if (rs && (deny || !fields(rs, "http dns") || json_object_size(rs) != 1 || !array(http) || !domains(dns)))
        return false;
    if ((term || orig) && (!http || !secret(term, ns) || !secret(orig, ns) ||
                           !eq(str(get(get(term, "secret"), "namespace")) ?: ns,
                               str(get(get(orig, "secret"), "namespace")) ?: ns)))
        return false;
    size_t i, j;
    json_t *x, *h;
    each(i, x, http) {
        if (!fields(x, "method path headers") || !expression(get(x, "method")) ||
            !expression(get(x, "path")) || !array(get(x, "headers")))
            return false;
        each(j, h, get(x, "headers")) if (!text(h) || !strchr(str(h), ':')) return false;
    }
    if (!json_array_size(get(p, "ports"))) return false;
    each(i, x, get(p, "ports")) {
        const char *num = str(get(x, "port")), *proto = str(get(x, "protocol"));
        if (!fields(x, "port protocol") || !num || !*num || strspn(num, "0123456789") != strlen(num) ||
            strlen(num) > 5 || !atoi(num) || atoi(num) > 65535)
            return false;
        if (get(x, "protocol") && !eq(proto, "TCP") && !eq(proto, "UDP") && !eq(proto, "ANY")) return false;
        if (http && !eq(proto, "TCP")) return false;
        if (dns && atoi(num) != 53 && atoi(num) != 5353) return false;
    }
    return true;
}
static bool direction(json_t *a, bool incoming, bool deny, const char *ns) {
    if (a && !json_is_array(a)) return false;
    size_t i, j, k;
    json_t *r, *x, *v;
    each(i, r, a) {
        if (!fields(r,
                    incoming
                        ? "fromEndpoints fromEntities toPorts icmps"
                        : "toEndpoints toEntities toFQDNs toCIDR toCIDRSet toPorts icmps toNodes toServices"))
            return false;
        json_t *eps = get(r, incoming ? "fromEndpoints" : "toEndpoints"),
               *entities = get(r, incoming ? "fromEntities" : "toEntities");
        json_t *fq = get(r, "toFQDNs"), *nets = get(r, "toCIDR"), *sets = get(r, "toCIDRSet"),
               *ps = get(r, "toPorts");
        json_t *nodes = get(r, "toNodes"), *services = get(r, "toServices"), *icmp = get(r, "icmps");
        if (!array(nodes) || !array(services) || !array(icmp) || (ps && icmp)) return false;
        each(j, x, nodes) if (!selector(x)) return false;
        each(j, x, services) {
            json_t *svc = get(x, "k8sService");
            if (!fields(x, "k8sService") || !fields(svc, "serviceName namespace") ||
                !text(get(svc, "serviceName")) || !text(get(svc, "namespace")))
                return false;
        }
        each(j, x, icmp) if (!json_is_object(x) || json_object_size(x)) return false;
        if (!array(eps) || !array(entities) || !array(nets) || !array(sets) || !array(ps) || !domains(fq) ||
            (!!eps + !!entities + !!fq + !!nets + !!sets + !!services + !!nodes) > 1 || (deny && fq))
            return false;
        each(j, x, eps) if (!selector(x)) return false;
        each(j, x, entities) if (!eq(str(x), "cluster") && !eq(str(x), "world") && !eq(str(x), "all") &&
                                 !eq(str(x), "host") && !eq(str(x), "kube-apiserver")) return false;
        each(j, x, nets) if (!in_cidr(str(x), 0)) return false;
        each(j, x, sets) {
            if (!fields(x, "cidr except") || !in_cidr(str(get(x, "cidr")), 0) || !array(get(x, "except")))
                return false;
            each(k, v, get(x, "except")) if (!in_cidr(str(v), 0)) return false;
        }
        each(j, x, ps) if (!ports(x, ns, deny)) return false;
    }
    return true;
}
bool valid_spec(json_t *spec, const char *ns) {
    if (!fields(spec,
                "description endpointSelector ingress egress ingressDeny egressDeny enableDefaultDeny") ||
        !selector(get(spec, "endpointSelector")))
        return false;
    json_t *d = get(spec, "enableDefaultDeny");
    if (d && (!fields(d, "ingress egress") || (get(d, "ingress") && !json_is_boolean(get(d, "ingress"))) ||
              (get(d, "egress") && !json_is_boolean(get(d, "egress")))))
        return false;
    return direction(get(spec, "ingress"), true, false, ns) &&
           direction(get(spec, "egress"), false, false, ns) &&
           direction(get(spec, "ingressDeny"), true, true, ns) &&
           direction(get(spec, "egressDeny"), false, true, ns);
}

static json_t *grants;
bool grants_init(void) {
    const char *env = getenv("K8S_IR_LABEL_GRANTS");
    if (!env) return true;
    grants = json_loads(env, JSON_REJECT_DUPLICATES, NULL);
    unsetenv("K8S_IR_LABEL_GRANTS");
    return json_is_object(grants) && getenv("K8S_IR_TOKENS");
}

// Authorization comes from the authenticated principal, never a Pod's
// requested service account. Protect existing permissions on edits too.
static bool allowed(json_t *doc, const char *ns, const char *user) {
    if (!doc) return false;
    json_t *labels = get(get(doc, "metadata"), "labels"), *val;
    const char *key;
    if (labels && !json_is_object(labels)) return false;
    json_object_foreach(labels, key, val) {
        if (!json_is_string(val) || strlen(str(val)) != json_string_length(val)) return false;
        if (!grants && !strstr(key, ".home.arpa/") && !strstr(key, "io.cilium.") &&
            !strstr(key, "io.kubernetes.pod."))
            continue;
        if (!user || eq(user, "system:admin")) continue;
        if (!json_equal(get(get(get(grants, user), ns), key), val)) return false;
    }
    return true;
}
static bool workload(json_t *doc, const char *ns, const char *user) {
    json_t *tmpl = get(get(doc, "spec"), "template") ?: get(doc, "template");
    return allowed(doc, ns, user) && (!tmpl || allowed(tmpl, ns, user));
}
void admit(sqlite3_context *ctx, int n, sqlite3_value **v) {
    const char *kind = (const char *)sqlite3_value_text(v[0]), *ns = (const char *)sqlite3_value_text(v[1]);
    const char *user = (const char *)sqlite3_value_text(v[4]);
    // Workload annotations may contain embedded NULs. Only identity labels
    // are interpreted as C strings. Keep the stricter parser for policies.
    bool standard = !strcmp(kind, "networkpolicies");
    bool policy = standard || !strncmp(kind, "cilium", 6);
    size_t flags = JSON_REJECT_DUPLICATES | (policy ? 0 : JSON_ALLOW_NUL);
    json_t *doc = json_loads((const char *)sqlite3_value_text(v[2]), flags, NULL);
    int status = sqlite3_value_int(v[5]);
    if (!json_is_object(doc))
        status = 422;
    else if (policy) {
        json_t *spec = get(doc, "spec"), *specs = get(doc, "specs"), *s;
        if (network_mode != 2 || (user && strcmp(user, "system:admin")))
            status = 403;
        else if (standard) {
            if (specs || !valid_network_policy(spec)) status = 422;
        } else if (spec ? specs || !valid_spec(spec, ns) : !json_array_size(specs))
            status = 422;
        size_t i;
        each(i, s, specs) if (!valid_spec(s, ns)) status = 422;
    } else {
        const char *old = (const char *)sqlite3_value_text(v[3]);
        json_t *prior = old ? json_loads(old, flags, NULL) : NULL;
        if (!workload(doc, ns, user) || (old && !workload(prior, ns, user))) status = 403;
        json_decref(prior);
    }
    json_decref(doc);
    sqlite3_result_int(ctx, status);
}
