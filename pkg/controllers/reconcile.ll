; Single-writer reconciliation. Each parent owns up to 64 stable slots.
; Walk only the missing bits, retaining the UIDs of all surviving children.
@scan = external constant i8
@reserve = external constant i8
@insert_rs = external constant i8
@insert_pod = external constant i8
@prune = external constant i8
@forget = external constant i8
@sync_scale = external constant i8
@replica_status = external constant i8
@job_status = external constant i8
@rs = private constant [12 x i8] c"replicasets\00"
@pods = private constant [5 x i8] c"pods\00"
@controller_error = private constant [29 x i8] c"Controller write failed: %s\0A\00"
@cache = internal global [12 x ptr] zeroinitializer

declare i64 @llvm.cttz.i64(i64, i1 immarg)

define internal ptr @statement(ptr %db, i32 %index, ptr %sql) {
entry:
  %slot = getelementptr ptr, ptr @cache, i32 %index
  %cached = load ptr, ptr %slot
  %cold = icmp eq ptr %cached, null
  br i1 %cold, label %prepare, label %done
prepare:
  call i32 @c_sqlite3_prepare_v2(ptr %db, ptr %sql, i32 -1, ptr %slot, ptr null)
  br label %done
done:
  %st = load ptr, ptr %slot
  ret ptr %st
}

; Text is borrowed from the active parent cursor until reset. Negative
; slot numbers mean the statement does not need a second parameter.
define internal i1 @write_row(ptr %db, i32 %index, ptr %sql, ptr %key, i32 %slot) {
entry:
  %st = call ptr @statement(ptr %db, i32 %index, ptr %sql)
  %valid = icmp ne ptr %st, null
  br i1 %valid, label %args, label %failed
args:
  %none = icmp eq ptr %key, null
  br i1 %none, label %write, label %bind
bind:
  %a = call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %key, i32 -1, ptr null)
  %ok = icmp eq i32 %a, 0
  br i1 %ok, label %check, label %failed
check:
  %has_slot = icmp sge i32 %slot, 0
  br i1 %has_slot, label %number, label %write
number:
  %b = call i32 @c_sqlite3_bind_int(ptr %st, i32 2, i32 %slot)
  %bound = icmp eq i32 %b, 0
  br i1 %bound, label %write, label %clear
write:
  %rc = call i32 @c_sqlite3_step(ptr %st)
  %done = icmp eq i32 %rc, 101
  br i1 %done, label %clear, label %report
report:
  ; sqlite3_reset on the parent cursor and ROLLBACK erase the error.
  %why = call ptr @c_sqlite3_errmsg(ptr %db)
  call i32 @c_dprintf(i32 2, ptr @controller_error, ptr %why)
  br label %clear
clear:
  %result = phi i1 [false, %number], [true, %write], [false, %report]
  call i32 @c_sqlite3_reset(ptr %st)
  call i32 @c_sqlite3_clear_bindings(ptr %st)
  ret i1 %result
failed:
  ret i1 false
}

define internal i1 @fill(ptr %db, i1 %deployment) {
entry:
  %query = call ptr @statement(ptr %db, i32 0, ptr @scan)
  %available = icmp ne ptr %query, null
  br i1 %available, label %start, label %fail
start:
  %flag = zext i1 %deployment to i32
  %command = select i1 %deployment, ptr @insert_rs, ptr @insert_pod
  %index = select i1 %deployment, i32 2, i32 3
  %rc = call i32 @c_sqlite3_bind_int(ptr %query, i32 1, i32 %flag)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %next, label %abort
next:
  %code = call i32 @c_sqlite3_step(ptr %query)
  switch i32 %code, label %abort [i32 101, label %done i32 100, label %read]
read:
  %uid = call ptr @c_sqlite3_column_text(ptr %query, i32 0)
  %count = call i64 @c_sqlite3_column_int64(ptr %query, i32 1)
  %used = call i64 @c_sqlite3_column_int64(ptr %query, i32 2)
  %bounded = icmp ule i64 %count, 64
  br i1 %bounded, label %plan, label %abort
plan:
  %full = icmp eq i64 %count, 64
  %width = and i64 %count, 63
  %end = shl i64 1, %width
  %bits = sub i64 %end, 1
  %mask = select i1 %full, i64 -1, i64 %bits
  %free = xor i64 %used, -1
  %missing = and i64 %mask, %free
  br label %loop
loop:
  %remaining = phi i64 [%missing, %plan], [%rest, %create]
  %empty = icmp eq i64 %remaining, 0
  br i1 %empty, label %next, label %claim
claim:
  %bit = call i64 @llvm.cttz.i64(i64 %remaining, i1 true)
  %slot = trunc i64 %bit to i32
  %claimed = call i1 @write_row(ptr %db, i32 1, ptr @reserve, ptr %uid, i32 %slot)
  br i1 %claimed, label %create, label %abort
create:
  %made = call i1 @write_row(ptr %db, i32 %index, ptr %command, ptr %uid, i32 %slot)
  %less = sub i64 %remaining, 1
  %rest = and i64 %remaining, %less
  br i1 %made, label %loop, label %abort
done:
  call i32 @c_sqlite3_reset(ptr %query)
  ret i1 true
abort:
  call i32 @c_sqlite3_reset(ptr %query)
  br label %fail
fail:
  ret i1 false
}

define i1 @reconcile(ptr %db) {
  %removed = call i1 @write_row(ptr %db, i32 4, ptr @prune, ptr @rs, i32 -1)
  br i1 %removed, label %release, label %fail
release:
  %released = call i1 @write_row(ptr %db, i32 5, ptr @forget, ptr null, i32 -1)
  br i1 %released, label %replicasets, label %fail
replicasets:
  %created = call i1 @fill(ptr %db, i1 true)
  br i1 %created, label %scale, label %fail
scale:
  %scaled = call i1 @write_row(ptr %db, i32 6, ptr @sync_scale, ptr null, i32 -1)
  br i1 %scaled, label %trim, label %fail
trim:
  %trimmed = call i1 @write_row(ptr %db, i32 4, ptr @prune, ptr @pods, i32 -1)
  br i1 %trimmed, label %clean, label %fail
clean:
  %cleaned = call i1 @write_row(ptr %db, i32 5, ptr @forget, ptr null, i32 -1)
  br i1 %cleaned, label %pods, label %fail
pods:
  %started = call i1 @fill(ptr %db, i1 false)
  br i1 %started, label %jobs, label %fail
jobs:
  %updated = call i1 @write_row(ptr %db, i32 7, ptr @job_status, ptr null, i32 -1)
  br i1 %updated, label %replicas, label %fail
replicas:
  %complete = call i1 @write_row(ptr %db, i32 8, ptr @replica_status, ptr null, i32 -1)
  ret i1 %complete
fail:
  ret i1 false
}

; Keep the large Job and OCI trigger programs out of unrelated writes.
; Requests own the single SQLite connection. Each callback runs a separate
; cached statement in the caller's transaction, with the original Pod UID.
@job_event = external constant i8
@launch_catalog = external constant i8
@launch_bundle = external constant i8
@catalog = external global i1
@job_fn = private constant [10 x i8] c"job_event\00"
@start_fn = private constant [12 x i8] c"start_group\00"

define i1 @register_controllers(ptr %db) {
  %a = call i32 @c_sqlite3_create_function(ptr %db, ptr @job_fn, i32 2, i32 1, ptr null, ptr @job_change, ptr null, ptr null)
  %b = call i32 @c_sqlite3_create_function(ptr %db, ptr @start_fn, i32 2, i32 1, ptr null, ptr @start_group, ptr null, ptr null)
  %both = or i32 %a, %b
  %ok = icmp eq i32 %both, 0
  ret i1 %ok
}

define internal void @job_change(ptr %ctx, i32 %argc, ptr %args) {
  call void @invoke(ptr %ctx, ptr %args, i32 9, ptr @job_event)
  ret void
}

define internal void @start_group(ptr %ctx, i32 %argc, ptr %args) {
  %oci = load i1, ptr @catalog
  %index = select i1 %oci, i32 10, i32 11
  %sql = select i1 %oci, ptr @launch_catalog, ptr @launch_bundle
  call void @invoke(ptr %ctx, ptr %args, i32 %index, ptr %sql)
  ret void
}

define internal void @invoke(ptr %ctx, ptr %args, i32 %index, ptr %sql) {
  %db = call ptr @c_sqlite3_context_db_handle(ptr %ctx)
  %uidarg = load ptr, ptr %args
  %uid = call ptr @c_sqlite3_value_text(ptr %uidarg)
  %argp = getelementptr ptr, ptr %args, i32 1
  %arg = load ptr, ptr %argp
  %flag = call i32 @c_sqlite3_value_int(ptr %arg)
  %ok = call i1 @write_row(ptr %db, i32 %index, ptr %sql, ptr %uid, i32 %flag)
  br i1 %ok, label %done, label %error
error:
  %msg = call ptr @c_sqlite3_errmsg(ptr %db)
  call void @c_sqlite3_result_error(ptr %ctx, ptr %msg, i32 -1)
  br label %done
done:
  ret void
}
