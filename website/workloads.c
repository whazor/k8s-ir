// Browser-only launcher. The two bundled programs share the guest.
// Keep the regular k8s-ir scheduler, log descriptors, pid watcher and probes.
#include <sqlite3.h>
#include <stdbool.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/prctl.h>
#include <signal.h>
#include <grp.h>

// Linux assigns different directory and symlink flag bits on ARM64.
int c_O_DIRECTORY(void) { return O_DIRECTORY; }
int c_O_NOFOLLOW(void) { return O_NOFOLLOW; }

bool network_start(void) { return true; }

bool network_sync(sqlite3 *db, void *base) {
    return sqlite3_exec(db, "INSERT INTO connected VALUES(1)", NULL, NULL, NULL) == SQLITE_OK;
}

// The disk is already visible at the same path in the guest. Only start
// PostgreSQL when the runtime resolved its writable PVC to that directory.
static bool has_database_volume(sqlite3_context *ctx, sqlite3_value *spec) {
    sqlite3_stmt *stmt = NULL;
    const char *sql = "SELECT 1 FROM json_each(?1,'$.mounts') "
        "WHERE value->>'$.destination'='/data/postgres' AND value->>'$.source'='/data/postgres' "
        "AND value->>'$.options[1]'='rw'";
    bool ok = sqlite3_prepare_v2(sqlite3_context_db_handle(ctx), sql, -1, &stmt, NULL) == SQLITE_OK
        && sqlite3_bind_value(stmt, 1, spec) == SQLITE_OK && sqlite3_step(stmt) == SQLITE_ROW;
    sqlite3_finalize(stmt);
    return ok;
}

void launch(sqlite3_context *ctx, int argc, sqlite3_value **args) {
    const char *image = (const char *)sqlite3_value_text(args[0]);
    const char *cid = (const char *)sqlite3_value_text(args[1]);
    int slot = sqlite3_value_int(args[2]), log = sqlite3_value_int(args[4]);
    bool pg = image && !strcmp(image, "demo/postgres:17");
    if (!image || (!pg && strcmp(image, "demo/market:1")) ||
        slot < 2 || slot > 254 || !cid || log < 3 || (pg && !has_database_volume(ctx, args[3]))) {
        sqlite3_result_int(ctx, 0);
        return;
    }
    pid_t pid = fork();
    if (pid) {
        sqlite3_result_int(ctx, pid);
        return;
    }
    if (dup2(log, 1) < 0 || dup2(log, 2) < 0) _exit(126);
    char cmd[160];
    snprintf(cmd, sizeof(cmd), "/bin/ip addr add 10.42.0.%d/32 dev lo 2>/dev/null || /bin/ip addr show lo | grep -q ' 10.42.0.%d/'", slot, slot);
    if (system(cmd) != 0) _exit(126);
    int fd = open(cid, O_CREAT | O_WRONLY | O_EXCL, 0600);
    if (fd < 0) _exit(126);
    dprintf(fd, "%d\n", getpid());
    close(fd);
    int uid = pg ? 70 : 71;
    if (setgroups(0, NULL) || setgid(uid) || setuid(uid) ||
        prctl(PR_SET_PDEATHSIG, SIGTERM)) _exit(126);
    if (pg) execl("/bin/sh", "sh", "/opt/k8s/postgres.sh", NULL);
    else execl("/opt/k8s/market", "market", NULL);
    perror("launch");
    _exit(127);
}
