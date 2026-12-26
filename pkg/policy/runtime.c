#include "policy.h"
#ifndef SO_NETNS_COOKIE
#include <asm/socket.h>
#endif
#include <bpf/bpf.h>
#include <bpf/libbpf.h>
#include <unistd.h>

struct event_base *loop;
struct endpoint pods[256];
struct rule *rules;
size_t count;
static json_t *documents;
static int ids = -1, slots = -1, perms = -1, state = -1;
static bool dirty = true, active;
static unsigned *ports;
static size_t nports;

static bool hook(struct bpf_object *obj, int cg, const char *name) {
    struct bpf_program *p = bpf_object__find_program_by_name(obj, name);
    return p && bpf_program__attach_cgroup(p, cg);
}
bool policy_attach(struct bpf_object *obj, int cg) {
    ids = bpf_object__find_map_fd_by_name(obj, "identities");
    slots = bpf_object__find_map_fd_by_name(obj, "slot_cookie");
    perms = bpf_object__find_map_fd_by_name(obj, "permissions");
    state = bpf_object__find_map_fd_by_name(obj, "enforcement");
    return ids >= 0 && slots >= 0 && perms >= 0 && state >= 0 && hook(obj, cg, "send4") &&
           hook(obj, cg, "protocols") && hook(obj, cg, "connect6") && hook(obj, cg, "send6") &&
           hook(obj, cg, "recv4") && hook(obj, cg, "recv6");
}
bool policy_identity(unsigned slot) {
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    uint64_t cookie, old;
    socklen_t len = sizeof(cookie);
    if (fd < 0) return false;
    int rc = getsockopt(fd, SOL_SOCKET, SO_NETNS_COOKIE, &cookie, &len);
    close(fd);
    if (rc || len != sizeof(cookie) || bpf_map_lookup_elem(slots, &slot, &old)) return false;
    if (old) bpf_map_delete_elem(ids, &old);
    return !bpf_map_update_elem(slots, &slot, &cookie, BPF_ANY) &&
           !bpf_map_update_elem(ids, &cookie, &slot, BPF_ANY);
}
static bool mode(unsigned m) {
    unsigned zero = 0;
    return !bpf_map_update_elem(state, &zero, &m, BPF_ANY);
}
static void invalidate(sqlite3_context *ctx, int n, sqlite3_value **v) {
    const char *resource = (const char *)sqlite3_value_text(v[0]);
    if (dirty || (!active && strncmp(resource, "cilium", 6) && strcmp(resource, "networkpolicies"))) return;
    if (state >= 0 && !mode(UPDATING)) {
        sqlite3_result_error(ctx, "cannot invalidate policy", -1);
        return;
    }
    dirty = true;
}
bool policy_init(sqlite3 *db, struct event_base *base) {
    loop = base;
    return !sqlite3_create_function(db, "policy_dirty", 1, SQLITE_UTF8, NULL, invalidate, NULL, NULL) &&
           !sqlite3_create_function(db, "policy_admit", 6, SQLITE_UTF8, NULL, admit, NULL, NULL) &&
           grants_init() && egress_init();
}

static bool add_port(unsigned port) {
    if (!port) return true;
    for (size_t i = 0; i < nports; i++) if (ports[i] == port) return true;
    unsigned *more = realloc(ports, (nports + 1) * sizeof(*ports));
    if (!more) return false;
    ports = more;
    ports[nports++] = port;
    return true;
}

static bool append(json_t *spec, const char *ns, bool standard) {
    if (standard ? !valid_network_policy(spec) : !valid_spec(spec, ns)) return false;
    struct rule *next = realloc(rules, (count + 1) * sizeof(*rules));
    if (!next) return false;
    rules = next;
    rules[count++] = (struct rule){standard, spec, ns};
    const char *directions[] = {"ingress", "egress", "ingressDeny", "egressDeny"};
    for (int d = 0; d < 4; d++) {
        size_t i, j, k;
        json_t *r, *p, *v;
        if (standard) {
            each(i, r, get(spec, directions[d])) each(j, p, get(r, "ports")) {
                unsigned start = json_integer_value(get(p, "port"));
                unsigned end = json_integer_value(get(p, "endPort")) ?: start;
                for (unsigned port = start; port <= end; port++) if (!add_port(port)) return false;
            }
            continue;
        }
        each(i, r, get(spec, directions[d])) each(j, p, get(r, "toPorts")) each(k, v, get(p, "ports")) {
            if (!add_port(atoi(str(get(v, "port"))))) return false;
        }
    }
    return true;
}
static bool snapshot(void) {
    for (int i = 1; i < 255; i++) {
        json_decref(pods[i].doc);
        json_decref(pods[i].nslabels);
        json_decref(pods[i].services);
        pods[i] = (struct endpoint){0};
    }
    json_decref(documents);
    documents = json_array();
    count = nports = 0;
    int rc;
    while ((rc = sqlite3_step(sql_policies)) == SQLITE_ROW) {
        json_t *doc =
            json_loads((const char *)sqlite3_column_text(sql_policies, 1), JSON_REJECT_DUPLICATES, NULL);
        const char *ns = (const char *)sqlite3_column_text(sql_policies, 0);
        if (!doc || json_array_append_new(documents, doc)) return false;
        if (*ns && !eq(ns, str(get(get(doc, "metadata"), "namespace")))) return false;
        ns = *ns ? str(get(get(doc, "metadata"), "namespace")) : "";
        json_t *s = get(doc, "spec");
        size_t i;
        if (s) {
            if (!append(s, ns, !strcmp((const char *)sqlite3_column_text(sql_policies, 2), "networkpolicies"))) return false;
        } else {
            if (!json_array_size(get(doc, "specs"))) return false;
            each(i, s, get(doc, "specs")) if (!append(s, ns, false)) return false;
        }
    }
    if (rc != SQLITE_DONE || !count) return rc == SQLITE_DONE;
    if (network_mode != 2) return false;
    json_t *dns = json_pack("{s:{s:{s:s}}}", "metadata", "labels", "k8s-app", "kube-dns");
    pods[1] = (struct endpoint){dns, get(get(dns, "metadata"), "labels"), NULL, "kube-system"};
    while ((rc = sqlite3_step(sql_identities)) == SQLITE_ROW) {
        unsigned slot = sqlite3_column_int(sql_identities, 0);
        json_t *doc =
            json_loads((const char *)sqlite3_column_text(sql_identities, 2), JSON_REJECT_DUPLICATES | JSON_ALLOW_NUL, NULL);
        if (!doc || pods[slot].doc) {
            json_decref(doc);
            return false;
        }
        size_t i, j;
        json_t *container, *port;
        each(i, container, get(get(doc, "spec"), "containers")) each(j, port, get(container, "ports"))
            if (get(port, "name") && !add_port(json_integer_value(get(port, "containerPort")))) return false;
        json_t *meta = get(doc, "metadata");
        const char *labels = (const char *)sqlite3_column_text(sql_identities, 3);
        pods[slot] = (struct endpoint){doc, get(meta, "labels"), labels ? json_loads(labels, 0, NULL) : NULL,
                                       str(get(meta, "namespace"))};
        pods[slot].services = json_loads((const char *)sqlite3_column_text(sql_identities, 4), 0, NULL);
        if (!pods[slot].services) return false;
        if (!eq(pods[slot].ns, (const char *)sqlite3_column_text(sql_identities, 1))) return false;
    }
    return rc == SQLITE_DONE;
}

bool install(struct flow f) {
    struct flow_key key = {f.src, f.ip, f.port, f.proto | (f.ipv6 ? IPV6_FLOW : 0)};
    struct tls tls = {0};
    int action = verdict(f, &tls);
    // The inspection gateway listens on IPv4. Never bypass it over IPv6.
    if (f.ipv6 && action == INSPECT) action = DROP;
    struct decision d = {action, 0};
    if (action == INSPECT || (action == DIRECT && (f.ip & 0xffffff00) != POD_NET && f.ip != KUBE_API)) {
        int p = gateway(f, tls);
        if (p <= 0)
            d.action = DROP;
        else {
            d.action = INSPECT;
            d.proxy = htons(p);
        }
    }
    if (f.port) {
        struct flow_key wildcard = {f.src, f.ip, 0, key.protocol};
        struct decision prior;
        if (bpf_map_lookup_elem(perms, &wildcard, &prior)) {
            if (d.action == DROP) return true;
        } else if (prior.action == d.action && prior.proxy == d.proxy)
            return true;
    } else if (d.action == DROP)
        return true;
    return !bpf_map_update_elem(perms, &key, &d, BPF_ANY);
}

// Fail closed throughout publication, including on map pressure. Keep
// exact denies when an otherwise permissive wildcard covers the same pair.
bool rebuild(void) {
    if (state < 0) return !count;
    if (!mode(UPDATING)) return false;
    expire_gateways();
    struct flow_key key;
    while (!bpf_map_get_next_key(perms, NULL, &key))
        if (bpf_map_delete_elem(perms, &key)) return false;
    if (!count) return mode(DISABLED);
    for (unsigned src = 2; src < 255; src++)
        if (pods[src].doc) {
            for (unsigned dst = 2; dst < 255; dst++)
                if (pods[dst].doc) {
                    if (!install((struct flow){src, POD_NET + dst, 0, 1})) return false;
                    for (size_t i = 0; i <= nports; i++) {
                        unsigned port = i ? ports[i - 1] : 0;
                        struct flow f = {src, POD_NET + dst, port, 6};
                        for (int family = 0; family < 2; family++) {
                            f.ipv6 = family;
                            f.proto = 6;
                            if (!install(f)) return false;
                            f.proto = 17;
                            if (!install(f)) return false;
                        }
                    }
                }
            // Never install a wildcard for the bridge. The dynamically allocated
            // inspection listeners may only be reached by kernel redirection.
            if (!install((struct flow){src, BRIDGE, 53, 6}) || !install((struct flow){src, BRIDGE, 53, 17}) ||
                !install((struct flow){src, BRIDGE, 443, 6}) ||
                !install((struct flow){src, KUBE_API, 443, 6}))
                return false;
        }
    return egress_install() && mode(ACTIVE);
}
bool policy_sync(sqlite3 *db) {
    if (!dirty) return true;
    bool ok = snapshot();
    sqlite3_reset(sql_policies);
    sqlite3_reset(sql_identities);
    if (!ok || !rebuild()) {
        fprintf(stderr, "policy snapshot failed, refusing traffic: %s\n", sqlite3_errmsg(db));
        return false;
    }
    active = count != 0;
    dirty = false;
    return true;
}
