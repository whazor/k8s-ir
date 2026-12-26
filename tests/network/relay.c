#include <assert.h>
#include <event2/event.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <unistd.h>

extern void relay_tcp(struct event_base *, int, int, struct sockaddr *, int);

// Inspect the relay sockets before any data moves, including the socket
// libevent creates when the caller does not supply an upstream descriptor.
static int check_socket(const struct event_base *base, const struct event *ev, void *arg) {
    if (!(event_get_events(ev) & EV_READ)) return 0;
    int enabled;
    socklen_t len = sizeof(enabled);
    assert(getsockopt(event_get_fd(ev), IPPROTO_TCP, TCP_NODELAY, &enabled, &len) == 0);
    assert(enabled == 1);
    ++*(int *)arg;
    return 0;
}

static void check_relay(int upstream) {
    struct event_base *base = event_base_new();
    int listener = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
    struct sockaddr *sa = (struct sockaddr *)&addr;
    socklen_t len = sizeof(addr);
    assert(bind(listener, sa, len) == 0);
    assert(getsockname(listener, sa, &len) == 0);
    assert(listen(listener, 1) == 0);

    int client = socket(AF_INET, SOCK_STREAM, 0);
    assert(connect(client, sa, len) == 0);
    int front = accept(listener, NULL, NULL);
    assert(front >= 0 && evutil_make_socket_nonblocking(front) == 0);
    relay_tcp(base, front, upstream, sa, len);
    int checked = 0;
    assert(event_base_foreach_event(base, check_socket, &checked) == 0);
    assert(checked == 2);

    int backend = accept(listener, NULL, NULL);
    assert(backend >= 0);
    close(listener);
    close(client);
    close(backend);
    event_base_dispatch(base);
    event_base_free(base);
}

int main(void) {
    check_relay(-1);
    int upstream = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
    assert(upstream >= 0);
    check_relay(upstream);
}
