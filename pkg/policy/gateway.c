#include "policy.h"
#include <event2/listener.h>
#include <event2/buffer.h>
#include <event2/bufferevent_ssl.h>
#include <openssl/ssl.h>
#include <openssl/err.h>
#include <openssl/x509v3.h>
#include <unistd.h>

extern void relay_tcp(struct event_base *, int, int, struct sockaddr_in *, int);
struct listener {
    unsigned ip, port;
    int local;
    bool active, raw;
    SSL_CTX *server, *client;
    char *version;
};
static struct listener listeners[256];
static size_t used;

static json_t *secret(const char *ns, const char *name) {
    sqlite3_stmt *s = sql_credentials;
    json_t *v = NULL;
    if (!sqlite3_bind_text(s, 1, ns, -1, SQLITE_STATIC) &&
        !sqlite3_bind_text(s, 2, name, -1, SQLITE_STATIC) && sqlite3_step(s) == SQLITE_ROW)
        v = json_loads((const char *)sqlite3_column_text(s, 0), JSON_REJECT_DUPLICATES, NULL);
    sqlite3_reset(s);
    sqlite3_clear_bindings(s);
    return v;
}
static BIO *pem(json_t *v, const char *name) {
    BIO *b = BIO_new(BIO_s_mem());
    if (!b) return NULL;
    const char *s = str(get(get(v, "stringData"), name));
    if (s)
        BIO_puts(b, s);
    else if ((s = str(get(get(v, "data"), name)))) {
        size_t n = strlen(s);
        unsigned char *buf = malloc(n + 4);
        int size = buf ? EVP_DecodeBlock(buf, (const unsigned char *)s, n) : -1;
        if (size > 0) BIO_write(b, buf, size);
        free(buf);
    }
    return b;
}
static bool configure(struct listener *l, json_t *cert, json_t *ca) {
    l->server = SSL_CTX_new(TLS_server_method());
    l->client = SSL_CTX_new(TLS_client_method());
    if (!l->server || !l->client) return false;
    SSL_CTX_set_verify(l->client, SSL_VERIFY_PEER, NULL);
    BIO *b = pem(cert, "tls.crt");
    X509 *leaf = b ? PEM_read_bio_X509(b, NULL, NULL, NULL) : NULL;
    bool ok = leaf && SSL_CTX_use_certificate(l->server, leaf);
    X509_free(leaf);
    X509 *chain;
    while (ok && (chain = PEM_read_bio_X509(b, NULL, NULL, NULL))) {
        ok = SSL_CTX_add1_chain_cert(l->server, chain);
        X509_free(chain);
    }
    BIO_free(b);
    b = pem(cert, "tls.key");
    EVP_PKEY *key = b ? PEM_read_bio_PrivateKey(b, NULL, NULL, "") : NULL;
    ok = ok && key && SSL_CTX_use_PrivateKey(l->server, key) && SSL_CTX_check_private_key(l->server);
    EVP_PKEY_free(key);
    BIO_free(b);
    b = pem(ca, "ca.crt");
    bool trusted = false;
    while (b && (chain = PEM_read_bio_X509(b, NULL, NULL, NULL))) {
        trusted |= X509_STORE_add_cert(SSL_CTX_get_cert_store(l->client), chain) == 1;
        X509_free(chain);
    }
    BIO_free(b);
    ERR_clear_error();
    return ok && trusted;
}
static struct bufferevent *accept_tls(struct event_base *base, void *arg) {
    struct listener *l = arg;
    SSL *s = SSL_new(l->server);
    return s ? bufferevent_openssl_socket_new(base, -1, s, BUFFEREVENT_SSL_ACCEPTING, BEV_OPT_CLOSE_ON_FREE)
             : NULL;
}
static void copy_headers(struct evkeyvalq *to, struct evkeyvalq *from, const char **keys) {
    for (; *keys; keys++) {
        const char *v = evhttp_find_header(from, *keys);
        if (v) evhttp_add_header(to, *keys, v);
    }
}
static void response(struct evhttp_request *up, void *arg) {
    struct evhttp_request *down = arg;
    if (!up) {
        evhttp_send_error(down, 502, NULL);
        return;
    }
    copy_headers(evhttp_request_get_output_headers(down), evhttp_request_get_input_headers(up),
                 (const char *[]){"Content-Type", "Content-Encoding", "Cache-Control", "Location",
                                  "WWW-Authenticate", "Mcp-Session-Id", NULL});
    evhttp_send_reply(down, evhttp_request_get_response_code(up), NULL, evhttp_request_get_input_buffer(up));
}
static const char *method(enum evhttp_cmd_type m) {
    switch (m) {
    case EVHTTP_REQ_GET:
        return "GET";
    case EVHTTP_REQ_POST:
        return "POST";
    case EVHTTP_REQ_HEAD:
        return "HEAD";
    case EVHTTP_REQ_PUT:
        return "PUT";
    case EVHTTP_REQ_DELETE:
        return "DELETE";
    case EVHTTP_REQ_PATCH:
        return "PATCH";
    case EVHTTP_REQ_OPTIONS:
        return "OPTIONS";
    default:
        return NULL;
    }
}
static struct flow client_flow(struct listener *l, uint32_t addr) {
    unsigned id = (addr & 0xffffff00) == POD_NET ? addr & 255 : 0;
    return (struct flow){id, l->ip, l->port, 6};
}
static void inspect(struct evhttp_request *req, void *arg) {
    struct listener *l = arg;
    struct evhttp_connection *conn = evhttp_request_get_connection(req);
    char *ip = NULL;
    uint16_t port;
    evhttp_connection_get_peer(conn, &ip, &port);
    struct flow f = client_flow(l, ip ? ntohl(inet_addr(ip)) : 0);
    f.method = method(evhttp_request_get_command(req));
    f.headers = evhttp_request_get_input_headers(req);
    const char *uri = evhttp_request_get_uri(req);
    const char *host = evhttp_find_header(f.headers, "Host");
    char path[4096];
    size_t n = strcspn(uri, "?");
    if (!l->active || f.src < 2 || !host || !f.method || !n || n >= sizeof(path) || *uri != '/') goto deny;
    memcpy(path, uri, n);
    path[n] = 0;
    // Policy and origin must agree on path interpretation. Reject ambiguous
    // encodings and strip method/path override headers on reconstruction.
    if (strpbrk(path, "%\\;#") || strstr(path, "//") || strstr(path, "/.")) goto deny;
    f.path = path;
    struct tls tls = {0};
    if (verdict(f, &tls) != INSPECT || !!tls.cert != !!l->server) goto deny;
    struct bufferevent *bev = NULL;
    if (l->server) {
        SSL *front = bufferevent_openssl_get_ssl(evhttp_connection_get_bufferevent(conn));
        const char *sni = SSL_get_servername(front, TLSEXT_NAMETYPE_host_name);
        if (!sni || strlen(sni) != strcspn(host, ":") || strncasecmp(sni, host, strlen(sni)) ||
            X509_check_host(SSL_CTX_get0_certificate(l->server), sni, 0, 0, NULL) != 1)
            goto deny;
        SSL *s = SSL_new(l->client);
        if (!s || !SSL_set1_host(s, sni) || !SSL_set_tlsext_host_name(s, sni)) {
            SSL_free(s);
            goto error;
        }
        bev = bufferevent_openssl_socket_new(loop, -1, s, BUFFEREVENT_SSL_CONNECTING, BEV_OPT_CLOSE_ON_FREE);
        if (!bev) {
            SSL_free(s);
            goto error;
        }
    }
    char target[INET_ADDRSTRLEN];
    struct in_addr addr = {htonl(l->ip)};
    inet_ntop(AF_INET, &addr, target, sizeof(target));
    struct evhttp_connection *up = evhttp_connection_base_bufferevent_new(loop, NULL, bev, target, l->port);
    if (!up) goto error;
    evhttp_connection_set_timeout(up, 30);
    evhttp_connection_set_max_body_size(up, 16 << 20);
    struct evhttp_request *out = evhttp_request_new(response, req);
    if (!out) {
        evhttp_connection_free(up);
        goto error;
    }
    struct evkeyvalq *headers = evhttp_request_get_output_headers(out);
    copy_headers(headers, f.headers,
                 (const char *[]){"Host", "Authorization", "Content-Type", "Accept", "Cookie",
                                  "Mcp-Session-Id", "MCP-Protocol-Version", "Last-Event-ID", "Origin", NULL});
    evhttp_add_header(headers, "Connection", "close");
    evbuffer_add_buffer(evhttp_request_get_output_buffer(out), evhttp_request_get_input_buffer(req));
    if (evhttp_make_request(up, out, evhttp_request_get_command(req), uri)) {
        evhttp_connection_free(up);
        goto error;
    }
    evhttp_connection_free_on_completion(up);
    return;
deny:
    evhttp_send_error(req, 403, "Policy denied");
    return;
error:
    evhttp_send_error(req, 502, NULL);
}

static void passthrough(struct evconnlistener *listener, int fd, struct sockaddr *sa, int len, void *arg) {
    struct listener *l = arg;
    struct flow f = client_flow(l, ntohl(((struct sockaddr_in *)sa)->sin_addr.s_addr));
    if (l->active && f.src >= 2 && verdict(f, &(struct tls){0}) == DIRECT) {
        int remote = outbound();
        struct sockaddr_in dst = {
            .sin_family = AF_INET, .sin_port = htons(l->port), .sin_addr.s_addr = htonl(l->ip)};
        if (remote >= 0) {
            relay_tcp(loop, fd, remote, &dst, sizeof(dst));
            return;
        }
    }
    close(fd);
}

void expire_gateways(void) {
    for (size_t i = 0; i < used; i++)
        listeners[i].active = false;
}
int gateway(struct flow f, struct tls t) {
    bool raw = (f.ip & 0xffffff00) != POD_NET;
    if (raw && verdict(f, &t) != DIRECT) return -1;
    json_t *cert = NULL, *ca = NULL;
    char version[96] = "";
    int result = -1;
    if (t.cert) {
        cert = secret(t.ns, t.cert);
        ca = secret(t.ns, t.ca);
        const char *a = str(get(get(cert, "metadata"), "resourceVersion")),
                   *b = str(get(get(ca, "metadata"), "resourceVersion"));
        if (!a || !b) goto done;
        snprintf(version, sizeof(version), "%s:%s", a, b);
    }
    for (size_t i = 0; i < used; i++) {
        struct listener *l = &listeners[i];
        if (l->ip == f.ip && l->port == f.port && !strcmp(l->version, version)) {
            l->active = true;
            result = l->local;
            goto done;
        }
    }
    if (used == 256) goto done;
    struct listener *l = &listeners[used];
    *l = (struct listener){.ip = f.ip, .port = f.port, .raw = raw, .version = strdup(version)};
    if (!l->version || (cert && !configure(l, cert, ca))) goto failed;
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(BRIDGE)};
    socklen_t len = sizeof(addr);
    int fd;
    if (raw) {
        struct evconnlistener *listener =
            evconnlistener_new_bind(loop, passthrough, l, LEV_OPT_CLOSE_ON_FREE | LEV_OPT_CLOSE_ON_EXEC, 64,
                                    (struct sockaddr *)&addr, len);
        if (!listener) goto failed;
        fd = evconnlistener_get_fd(listener);
    } else {
        struct evhttp *h = evhttp_new(loop);
        if (!h) goto failed;
        evhttp_set_timeout(h, 30);
        evhttp_set_max_body_size(h, 8 << 20);
        evhttp_set_max_headers_size(h, 32768);
        evhttp_set_allowed_methods(h, EVHTTP_REQ_GET | EVHTTP_REQ_HEAD | EVHTTP_REQ_POST | EVHTTP_REQ_PUT |
                                          EVHTTP_REQ_DELETE | EVHTTP_REQ_PATCH | EVHTTP_REQ_OPTIONS);
        if (cert) evhttp_set_bevcb(h, accept_tls, l);
        evhttp_set_gencb(h, inspect, l);
        struct evhttp_bound_socket *bound = evhttp_bind_socket_with_handle(h, "10.42.0.1", 0);
        if (!bound) {
            evhttp_free(h);
            goto failed;
        }
        fd = evhttp_bound_socket_get_fd(bound);
    }
    used++;
    if (getsockname(fd, (struct sockaddr *)&addr, &len)) goto done;
    l->active = true;
    result = l->local = ntohs(addr.sin_port);
    goto done;
failed:
    SSL_CTX_free(l->server);
    SSL_CTX_free(l->client);
    free(l->version);
done:
    json_decref(cert);
    json_decref(ca);
    return result;
}
