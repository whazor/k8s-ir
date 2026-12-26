#pragma once
#define _GNU_SOURCE
#include <sched.h>
#include <ctype.h>
#include <bpf/libbpf.h>
#include <bpf/bpf.h>
#include <event2/listener.h>
#include <event2/dns.h>
#include <event2/dns_struct.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <netinet/tcp.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/inotify.h>
#include <ftw.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#include <event2/buffer.h>
#include <event2/bufferevent.h>
#include <event2/bufferevent_ssl.h>
#include <event2/event.h>
#include <event2/http.h>
#include <openssl/ssl.h>
#include <openssl/sha.h>
#include <sqlite3.h>
#include <jansson.h>

// Only the additional arguments at the variadic call sites are specified.
typedef void varargs_snprintf(int, int, int);
typedef void varargs_open(void);
typedef void varargs_printf(int);
typedef void varargs_dprintf(const char *);
typedef void varargs_prctl(unsigned long, unsigned long, unsigned long, unsigned long);
typedef void varargs_execl(const char *, const char *, const char *, const char *,
                          const char *, const char *);
typedef void varargs_openat(mode_t);
typedef void varargs_fcntl(int);
typedef void varargs_evbuffer_add_printf(int, const char *, const char *);
