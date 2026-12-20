// Service proxy for connected, unprivileged namespaces. Each UDP client has
// one connected backend socket, so replies leave from the original VIP:port.
#include <arpa/inet.h>
#include <event2/event.h>
#include <event2/listener.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <stdio.h>

// Matches %route in services.ll. IPs and the lower 16 port bits are in wire order.
struct route {
    unsigned ip, port, size, ips[64], ports[64], cursor;
};
enum { UDP = 1 << 16, V6 = 1 << 17 };
extern void *proxy_listen(struct event_base *, struct route *);
extern void relay_tcp(struct event_base *, int, int, struct sockaddr *, int);

union address {
    struct sockaddr sa;
    struct sockaddr_in v4;
    struct sockaddr_in6 v6;
};

static socklen_t address(union address *a, struct route *r, unsigned ip, unsigned port) {
    if (r->port & V6) {
        a->v6 = (struct sockaddr_in6){.sin6_family = AF_INET6, .sin6_port = port};
        unsigned char *p = a->v6.sin6_addr.s6_addr;
        p[0] = 0xfd;
        p[1] = ip == r->ip ? 0x43 : 0x42;
        p[15] = ntohl(ip) & 255;
        return sizeof(a->v6);
    }
    a->v4 = (struct sockaddr_in){.sin_family = AF_INET, .sin_port = port, .sin_addr.s_addr = ip};
    return sizeof(a->v4);
}

static void accept6(struct evconnlistener *listener, int fd, struct sockaddr *peer, int len, void *arg) {
    struct route *r = arg;
    unsigned i = r->cursor++ % r->size;
    union address dst;
    socklen_t n = address(&dst, r, r->ips[i], r->ports[i]);
    relay_tcp(evconnlistener_get_base(listener), fd, -1, &dst.sa, n);
}

struct listener {
    struct route *route;
    struct event *read;
    struct session *clients;
};
struct session {
    struct listener *owner;
    struct session *next;
    union address client;
    socklen_t len;
    struct event *read;
    unsigned ip, port;
};
static unsigned sessions;
static unsigned char packet[65536]; // callbacks run serially
static const struct timeval idle = {30, 0};

static void release(struct session *s) {
    struct session **link = &s->owner->clients;
    while (*link != s)
        link = &(*link)->next;
    *link = s->next;
    close(event_get_fd(s->read));
    event_free(s->read);
    free(s);
    sessions--;
}

static void reply(int fd, short events, void *arg) {
    struct session *s = arg;
    ssize_t n = (events & EV_READ) ? recv(fd, packet, sizeof(packet), 0) : -1;
    if (n < 0) return release(s);
    sendto(event_get_fd(s->owner->read), packet, n, 0, &s->client.sa, s->len);
}

static struct session *session(struct listener *l, union address peer, socklen_t len) {
    struct route *r = l->route;
    for (struct session *s = l->clients; s; s = s->next) {
        if (s->len != len || memcmp(&s->client, &peer, len)) continue;
        for (unsigned i = 0; i < r->size; i++)
            if (r->ips[i] == s->ip && r->ports[i] == s->port) return s;
        release(s);
        break;
    }
    if (sessions >= 4096) return NULL;
    int fd = socket(peer.sa.sa_family, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0) return NULL;
    unsigned i = r->cursor++ % r->size;
    union address dst;
    socklen_t n = address(&dst, r, r->ips[i], r->ports[i]);
    struct session *s = calloc(1, sizeof(*s));
    if (!s || connect(fd, &dst.sa, n) ||
        !(s->read = event_new(event_get_base(l->read), fd, EV_READ | EV_PERSIST, reply, s))) {
        close(fd);
        free(s);
        return NULL;
    }
    s->owner = l;
    s->next = l->clients;
    s->client = peer;
    s->len = len;
    s->ip = r->ips[i];
    s->port = r->ports[i];
    l->clients = s;
    sessions++;
    return s;
}

static void forward(int fd, short events, void *arg) {
    union address peer = {0};
    socklen_t len = sizeof(peer);
    ssize_t n = recvfrom(fd, packet, sizeof(packet), 0, &peer.sa, &len);
    if (n < 0) return;
    struct session *s = session(arg, peer, len);
    if (s && (event_add(s->read, &idle) || send(event_get_fd(s->read), packet, n, 0) < 0)) release(s);
}

void *transport_listen(struct event_base *base, struct route *r) {
    union address local;
    socklen_t n = address(&local, r, r->ip, r->port);
    if (!(r->port & (V6 | UDP))) return proxy_listen(base, r);
    int kind = r->port & UDP ? SOCK_DGRAM : SOCK_STREAM;
    int fd = socket(local.sa.sa_family, kind | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (fd < 0) return NULL;
    int one = 1;
    // The local route covers the entire VIP prefix, but an IPv6 bind
    // still requires FREEBIND for addresses not assigned to a device.
    if (((r->port & V6) && setsockopt(fd, IPPROTO_IPV6, IPV6_FREEBIND, &one, sizeof(one))) ||
        (kind == SOCK_STREAM && setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one))) ||
        bind(fd, &local.sa, n)) {
        perror("bind Service");
        close(fd);
        return NULL;
    }
    if (kind == SOCK_STREAM) {
        struct evconnlistener *listener =
            evconnlistener_new(base, accept6, r, LEV_OPT_CLOSE_ON_FREE, 128, fd);
        if (!listener) close(fd);
        return listener;
    }
    struct listener *l = calloc(1, sizeof(*l));
    if (!l || !(l->read = event_new(base, fd, EV_READ | EV_PERSIST, forward, l)) ||
        event_add(l->read, NULL)) {
        if (l && l->read) event_free(l->read);
        free(l);
        close(fd);
        return NULL;
    }
    l->route = r;
    return l;
}

void transport_close(void *listener, struct route *r) {
    if (!(r->port & UDP)) return evconnlistener_free(listener);
    struct listener *l = listener;
    while (l->clients)
        release(l->clients);
    close(event_get_fd(l->read));
    event_free(l->read);
    free(l);
}
