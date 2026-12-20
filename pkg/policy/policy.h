#pragma once
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <arpa/inet.h>
#include <event2/event.h>
#include <event2/http.h>
#include <jansson.h>
#include <sqlite3.h>
#include "wire.h"

#define get json_object_get
#define str json_string_value
#define each(i, x, list) json_array_foreach((list), i, x)
#define eq(a, b) ((a) && (b) && strcmp((a), (b)) == 0)
struct endpoint {
    json_t *doc, *labels, *nslabels;
    const char *ns;
    json_t *services;
};
struct rule {
    bool kubernetes;
    json_t *spec;
    const char *ns;
};
struct flow {
    unsigned src, ip, port, proto;
    const char *method, *path, *dns;
    struct evkeyvalq *headers;
    bool ipv6;
};
struct tls {
    const char *ns, *cert, *ca;
};
extern struct endpoint pods[256];
extern struct rule *rules;
extern size_t count;
extern struct event_base *loop;
extern sqlite3_stmt *sql_policies, *sql_identities, *sql_credentials;
extern int network_mode;
bool grants_init(void);
bool may_resolve(unsigned, const char *);
bool fields(json_t *, const char *);
bool selector(json_t *);
bool valid_network_policy(json_t *);
bool network_grant(struct rule, struct flow, bool, bool *);
bool valid_spec(json_t *, const char *);
int verdict(struct flow, struct tls *);
bool match_domain(json_t *, const char *);
bool in_cidr(const char *, uint32_t);
void admit(sqlite3_context *, int, sqlite3_value **);
bool install(struct flow);
bool rebuild(void);
int gateway(struct flow, struct tls);
void expire_gateways(void);
bool egress_init(void);
bool egress_install(void);
bool learned(unsigned, unsigned, json_t *);
int outbound(void);
