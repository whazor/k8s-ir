// Browser-only launcher. The two bundled programs share the disposable guest.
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

void launch(sqlite3_context *ctx, int argc, sqlite3_value **args) {
    const char *image = (const char *)sqlite3_value_text(args[0]);
    const char *cid = (const char *)sqlite3_value_text(args[1]);
    int slot = sqlite3_value_int(args[2]), log = sqlite3_value_int(args[4]);
    bool pg = image && !strcmp(image, "demo/postgres:17");
    if (!image || (!pg && strcmp(image, "demo/market:1")) ||
        slot < 2 || slot > 254 || !cid || log < 3) {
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
    if (pg) execl("/bin/sh", "sh", "/tmp/postgres.sh", NULL);
    else execl("/tmp/market", "market", NULL);
    perror("launch");
    _exit(127);
}
