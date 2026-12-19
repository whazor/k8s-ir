// A small PostgreSQL-backed shopping list served from the app Pod.
#include <event2/event.h>
#include <event2/http.h>
#include <event2/buffer.h>
#include <libpq-fe.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <signal.h>

static PGconn *db;

static int connect_db(void) {
    // The browser guest shares loopback. The Kubernetes Pod uses Service DNS.
    const char *host = getenv("PGHOST");
    const char *keys[] = {"host", "dbname", "user", "sslmode", "connect_timeout", NULL};
    const char *values[] = {host ? host : "127.0.0.1", "postgres", "postgres", "disable", "2", NULL};
    db = PQconnectdbParams(keys, values, 0);
    if (PQstatus(db) != CONNECTION_OK) return 0;
    PGresult *r = PQexec(db, "SELECT to_regclass('groceries')");
    int exists = PQresultStatus(r) == PGRES_TUPLES_OK && !PQgetisnull(r, 0, 0);
    PQclear(r);
    if (exists) return 1;
    r = PQexec(db,
        "CREATE TABLE groceries (id serial PRIMARY KEY, item text NOT NULL, done boolean DEFAULT false);"
        "INSERT INTO groceries (item,done) VALUES ('Sourdough',false),('Cherry tomatoes',false),('Fresh basil',true)");
    int ok = PQresultStatus(r) == PGRES_COMMAND_OK;
    PQclear(r);
    return ok;
}

static void handle(struct evhttp_request *req, void *unused) {
    const char *path = evhttp_request_get_uri(req);
    enum evhttp_cmd_type method = evhttp_request_get_command(req);
    struct evbuffer *out = evbuffer_new();
    const char *mime = "application/json";
    int status = 200;
    PGresult *r = NULL;
    if (!connect_db()) goto offline;
    const char *file = NULL;
    if (!strcmp(path, "/")) file = "/opt/k8s/market.html";
    if (!strcmp(path, "/preview")) file = "/opt/k8s/preview.html";
    if (!strcmp(path, "/preview.js")) file = "/opt/k8s/preview.js";
    if (method == EVHTTP_REQ_GET && file) {
        FILE *page = fopen(file, "r");
        if (!page) goto offline;
        char buf[4096];
        size_t n;
        while ((n = fread(buf, 1, sizeof(buf), page))) evbuffer_add(out, buf, n);
        fclose(page);
        mime = !strcmp(path, "/preview.js") ? "text/javascript" : "text/html; charset=utf-8";
        goto reply;
    }
    if (method == EVHTTP_REQ_GET && !strcmp(path, "/healthz")) {
        r = PQexec(db, "SELECT count(*) FROM groceries");
        if (PQresultStatus(r) != PGRES_TUPLES_OK) goto offline;
        evbuffer_add_printf(out, "ok");
        mime = "text/plain";
        goto reply;
    }
    if (method == EVHTTP_REQ_POST) {
        const char *sql = !strcmp(path, "/add") ? "INSERT INTO groceries(item) VALUES ($1)" :
            !strcmp(path, "/toggle") ? "UPDATE groceries SET done=NOT done WHERE id=$1" :
            !strcmp(path, "/remove") ? "DELETE FROM groceries WHERE id=$1" : NULL;
        char data[512];
        int n = evbuffer_remove(evhttp_request_get_input_buffer(req), data, sizeof(data));
        if (!sql || n < 1 || n >= sizeof(data) || memchr(data, 0, n)) {
            status = 400;
            goto reply;
        }
        data[n] = 0;
        const char *params[] = {data};
        r = PQexecParams(db, sql, 1, NULL, params, NULL, NULL, 0);
        if (PQresultStatus(r) != PGRES_COMMAND_OK) goto offline;
        PQclear(r);
    } else if (method != EVHTTP_REQ_GET || strcmp(path, "/items")) {
        status = 404;
        goto reply;
    }
    r = PQexec(db, "SELECT coalesce(json_agg(g ORDER BY done,id),'[]') FROM groceries g");
    if (PQresultStatus(r) != PGRES_TUPLES_OK) goto offline;
    evbuffer_add_printf(out, "%s", PQgetvalue(r, 0, 0));
    goto reply;
offline:
    status = 503;
reply:
    PQclear(r);
    // Let PostgreSQL finish a smart shutdown between requests on rollout.
    PQfinish(db);
    db = NULL;
    evhttp_add_header(evhttp_request_get_output_headers(req), "Content-Type", mime);
    evhttp_send_reply(req, status, NULL, out);
    evbuffer_free(out);
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    struct event_base *base = event_base_new();
    struct evhttp *http = evhttp_new(base);
    evhttp_set_max_body_size(http, 512);
    evhttp_set_gencb(http, handle, NULL);
    if (evhttp_bind_socket(http, "0.0.0.0", 8090)) return 1;
    return event_base_dispatch(base);
}
