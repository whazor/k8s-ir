@arm_name = private constant [13 x i8] c"arm_deadline\00"

; One timer serves the whole cluster. Idle servers have no deadline tick.
@timer = internal global ptr null
declare i1 @run_expire(ptr, ptr)
declare void @refresh_services(ptr)
declare void @publish_changes(ptr)

define internal void @expired(i32 %fd, i16 %events, ptr %db) {
  %committed = call i1 @run_expire(ptr %db, ptr null)
  br i1 %committed, label %publish, label %done
publish:
  call void @refresh_services(ptr %db)
  call void @publish_changes(ptr %db)
  br label %done
done:
  ret void
}

define internal void @arm(ptr %ctx, i32 %argc, ptr %args) {
  %event = load ptr, ptr @timer
  %arg = load ptr, ptr %args
  %ms = call i32 @c_sqlite3_value_int(ptr %arg)
  %cancel = icmp slt i32 %ms, 0
  br i1 %cancel, label %clear, label %set
clear:
  call i32 @c_event_del(ptr %event)
  ret void
set:
  %size = call i64 @c_size_timeval()
  %delay = alloca i8, i64 %size, align 16
  %s = call ptr @c_timeval_tv_sec(ptr %delay)
  %us = call ptr @c_timeval_tv_usec(ptr %delay)
  %time = zext i32 %ms to i64
  %seconds = udiv i64 %time, 1000
  %rest = urem i64 %time, 1000
  %micros = mul i64 %rest, 1000
  store i64 %seconds, ptr %s
  store i64 %micros, ptr %us
  call i32 @c_event_add(ptr %event, ptr %delay)
  ret void
}

define i1 @deadlines(ptr %db, ptr %base) {
  %event = call ptr @c_event_new(ptr %base, i32 -1, i16 0, ptr @expired, ptr %db)
  store ptr %event, ptr @timer
  %rc = call i32 @c_sqlite3_create_function(ptr %db, ptr @arm_name, i32 1, i32 1, ptr null, ptr @arm, ptr null, ptr null)
  %ok = icmp eq i32 %rc, 0
  %allocated = icmp ne ptr %event, null
  %ready = and i1 %ok, %allocated
  ret i1 %ready
}
