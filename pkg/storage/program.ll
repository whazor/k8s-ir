; One connection lives for the lifetime of the event loop. Generated arrays
; have an extra zero slot as a sentinel. Single handles hold exactly one stmt.
@rollback = private constant [9 x i8] c"ROLLBACK\00"
@invalid = private constant [5 x i8] c"%s: \00"
@shape = private constant [33 x i8] c"Invalid SQL statement count: %s\0A\00"
@failure = private constant [9 x i8] c"SQL: %s\0A\00"

define i1 @sql_compile(ptr %db, ptr %source, ptr %slots, i64 %capacity, ptr %name) {
entry:
  %tail = alloca ptr
  %out = alloca ptr
  %flags = call i32 @c_SQLITE_PREPARE_PERSISTENT()
  br label %compile
compile:
  %i = phi i64 [0, %entry], [%next, %save]
  %sql = phi ptr [%source, %entry], [%rest, %save]
  %rc = call i32 @c_sqlite3_prepare_v3(ptr %db, ptr %sql, i32 -1, i32 %flags, ptr %out, ptr %tail)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %check, label %fail
check:
  %stmt = load ptr, ptr %out
  %end = icmp eq ptr %stmt, null
  br i1 %end, label %done, label %bounds
bounds:
  %room = icmp ult i64 %i, %capacity
  br i1 %room, label %save, label %extra
save:
  %dest = getelementptr ptr, ptr %slots, i64 %i
  store ptr %stmt, ptr %dest
  %rest = load ptr, ptr %tail
  %next = add i64 %i, 1
  br label %compile
done:
  %nonempty = icmp ne i64 %i, 0
  br i1 %nonempty, label %success, label %invalid
success:
  ret i1 true
extra:
  call i32 @c_sqlite3_finalize(ptr %stmt)
  br label %invalid
invalid:
  call i32 @c_dprintf(i32 2, ptr @shape, ptr %name)
  br label %cleanup
fail:
  call i32 @c_dprintf(i32 2, ptr @invalid, ptr %name)
  %why = call ptr @c_sqlite3_errmsg(ptr %db)
  call i32 @c_dprintf(i32 2, ptr @failure, ptr %why)
  br label %cleanup
; Never let a retry execute a partially compiled script.
cleanup:
  %n = phi i64 [%i, %fail], [%i, %invalid], [%prev, %release]
  %empty = icmp eq i64 %n, 0
  br i1 %empty, label %failed, label %release
release:
  %prev = sub i64 %n, 1
  %slot = getelementptr ptr, ptr %slots, i64 %prev
  %cached = load ptr, ptr %slot
  call i32 @c_sqlite3_finalize(ptr %cached)
  store ptr null, ptr %slot
  br label %cleanup
failed:
  ret i1 false
}

; Consume every row, including SELECTs used for side effects in timers.
; Row callbacks borrow column storage only until the next step or reset.
define i1 @sql_execute(ptr %db, ptr %program, ptr %row) {
entry:
  %discard = icmp eq ptr %row, null
  br label %loop
loop:
  %slot = phi ptr [%program, %entry], [%next, %advance]
  %stmt = load ptr, ptr %slot
  %end = icmp eq ptr %stmt, null
  br i1 %end, label %done, label %step
step:
  %code = call i32 @c_sqlite3_step(ptr %stmt)
  switch i32 %code, label %error [i32 100, label %result i32 101, label %advance]
result:
  br i1 %discard, label %step, label %invoke
invoke:
  %ok = call i1 %row(ptr %db, ptr %stmt)
  br i1 %ok, label %step, label %reset
advance:
  call i32 @c_sqlite3_reset(ptr %stmt)
  %next = getelementptr ptr, ptr %slot, i64 1
  br label %loop
done:
  ret i1 true
error:
  %why = call ptr @c_sqlite3_errmsg(ptr %db)
  call i32 @c_dprintf(i32 2, ptr @failure, ptr %why)
  br label %reset
reset:
  call i32 @c_sqlite3_reset(ptr %stmt)
  %auto = call i32 @c_sqlite3_get_autocommit(ptr %db)
  %open = icmp eq i32 %auto, 0
  br i1 %open, label %abort, label %fail
abort:
  call i32 @c_sqlite3_exec(ptr %db, ptr @rollback, ptr null, ptr null, ptr null)
  br label %fail
fail:
  ret i1 false
}
