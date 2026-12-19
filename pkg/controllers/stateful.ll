; Coalesce replica changes on the event loop. One turn can advance each
; StatefulSet by one ordinal. Further changes wake the loop via triggers.
declare i1 @run_set_step(ptr, ptr)
@timer = internal global ptr null
@fn = private constant [14 x i8] c"schedule_sets\00"
declare void @publish_changes(ptr)
declare void @refresh_services(ptr)

define internal void @step(i32 %fd, i16 %events, ptr %db) {
  %ok = call i1 @run_set_step(ptr %db, ptr null)
  br i1 %ok, label %publish, label %done
publish:
  call void @refresh_services(ptr %db)
  call void @publish_changes(ptr %db)
  ret void
done:
  ret void
}

define internal void @schedule(ptr %ctx, i32 %argc, ptr %args) {
  %event = load ptr, ptr @timer
  %size = call i64 @c_size_timeval()
  %delay = alloca i8, i64 %size, align 16
  %sec = call ptr @c_timeval_tv_sec(ptr %delay)
  %us = call ptr @c_timeval_tv_usec(ptr %delay)
  store i64 0, ptr %sec
  store i64 10000, ptr %us
  call i32 @c_event_add(ptr %event, ptr %delay)
  ret void
}

define i1 @stateful(ptr %db, ptr %base) {
  %event = call ptr @c_event_new(ptr %base, i32 -1, i16 0, ptr @step, ptr %db)
  store ptr %event, ptr @timer
  %rc = call i32 @c_sqlite3_create_function(ptr %db, ptr @fn, i32 0, i32 1, ptr null, ptr @schedule, ptr null, ptr null)
  %ok = icmp eq i32 %rc, 0
  %allocated = icmp ne ptr %event, null
  %ready = and i1 %ok, %allocated
  ret i1 %ready
}
