#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sqlite3.h>

typedef bool (*row_fn)(sqlite3 *, sqlite3_stmt *);
extern bool sql_compile(sqlite3 *, const char *, sqlite3_stmt **, uint64_t, const char *);
extern bool sql_execute(sqlite3 *, sqlite3_stmt **, row_fn);
extern bool run_running(sqlite3 *, row_fn);

static int rows;
static bool abort_batch;
static bool collect(sqlite3 *db, sqlite3_stmt *stmt) {
    assert(!sqlite3_get_autocommit(db));
    ++rows;
    assert(sqlite3_column_int(stmt, 0) == rows);
    return !abort_batch;
}

static void started(sqlite3_context *ctx, int argc, sqlite3_value **argv) {
    sqlite3_result_int(ctx, 1);
}

int main(void) {
    sqlite3 *db;
    assert(sqlite3_open(":memory:", &db) == SQLITE_OK);
    // A cold runner must discard BEGIN if it cannot prepare the UPDATE.
    assert(!run_running(db, NULL));
    assert(!sqlite3_next_stmt(db, NULL));
    assert(sqlite3_exec(db, "CREATE TABLE tasks(running,started_at,pid,exit_code,cid);"
                            "INSERT INTO tasks VALUES(0,NULL,1,NULL,1)", NULL, NULL, NULL) == SQLITE_OK);
    assert(sqlite3_create_function(db, "started", 1, SQLITE_UTF8, NULL, started, NULL, NULL) == SQLITE_OK);
    assert(run_running(db, NULL));
    assert(sqlite3_changes(db) == 1);
    assert(run_running(db, NULL));
    assert(sqlite3_changes(db) == 0);
    int count = 0;
    for (sqlite3_stmt *s = sqlite3_next_stmt(db, NULL); s; s = sqlite3_next_stmt(db, s)) {
        assert(sqlite3_stmt_status(s, SQLITE_STMTSTATUS_RUN, 0) == 2);
        assert(sqlite3_stmt_status(s, SQLITE_STMTSTATUS_REPREPARE, 0) == 0);
        ++count;
    }
    assert(count == 3);

    sqlite3_stmt *slots[5] = {0};
    assert(!sql_compile(db, "SELECT 1; SELECT 2", slots, 1, "single"));
    assert(!slots[0]);
    assert(sql_compile(db, "BEGIN; INSERT INTO tasks(cid) VALUES('a;b');"
                           "SELECT rowid FROM tasks ORDER BY rowid;"
                           "COMMIT; -- trailing comment", slots, 4, "batch"));
    assert(sql_execute(db, slots, collect) && rows == 2);
    // Abort on the first row of the next batch. A retry must see the same count.
    abort_batch = true;
    rows = 0;
    assert(!sql_execute(db, slots, collect) && rows == 1);
    assert(sqlite3_get_autocommit(db));
    rows = 0;
    abort_batch = false;
    assert(sql_execute(db, slots, collect) && rows == 3);

    // A constraint violation must also reset the failing statement for reuse.
    sqlite3_stmt *insert[4] = {0};
    assert(sql_compile(db, "BEGIN; INSERT INTO tasks(rowid) VALUES(3); COMMIT;",
                       insert, 3, "insert"));
    assert(!sql_execute(db, insert, NULL));
    assert(sqlite3_get_autocommit(db));
    assert(sqlite3_exec(db, "DELETE FROM tasks WHERE rowid=3", NULL, NULL, NULL) == SQLITE_OK);
    assert(sql_execute(db, insert, NULL));

    sqlite3_stmt *s;
    while ((s = sqlite3_next_stmt(db, NULL)))
        assert(sqlite3_finalize(s) == SQLITE_OK);
    assert(sqlite3_close(db) == SQLITE_OK);
}
