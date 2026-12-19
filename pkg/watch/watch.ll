declare void @api_error(ptr, i32)
; Stream slots are exclusively owned by the event loop. SQLite stores only
; numeric slot IDs. Closing the connection invalidates a slot before reuse.
@streams = internal global [256 x ptr] zeroinitializer
@active = internal global i32 0
@sql_subscribe_sql = external global ptr
declare i1 @run_publish(ptr, ptr)
@header = private constant [13 x i8] c"Content-Type\00"
@json = private constant [17 x i8] c"application/json\00"

define internal void @closed(ptr %conn, ptr %slot) {
  store ptr null, ptr %slot
  %n = load i32, ptr @active
  %left = sub i32 %n, 1
  store i32 %left, ptr @active
  ret void
}

define void @subscribe(ptr %db, ptr %req) {
entry:
  br label %scan
scan:
  %i = phi i32 [0, %entry], [%next, %advance]
  %slot = getelementptr ptr, ptr @streams, i32 %i
  %old = load ptr, ptr %slot
  %free = icmp eq ptr %old, null
  br i1 %free, label %prepare, label %advance
advance:
  %next = add i32 %i, 1
  %more = icmp ult i32 %next, 256
  br i1 %more, label %scan, label %fail
prepare:
  %st = load ptr, ptr @sql_subscribe_sql
  %rc = call i32 @c_sqlite3_bind_int(ptr %st, i32 1, i32 %i)
  %ok = icmp eq i32 %rc, 0
  br i1 %ok, label %register, label %fail
register:
  %row = call i32 @c_sqlite3_step(ptr %st)
  call i32 @c_sqlite3_reset(ptr %st)
  %done = icmp eq i32 %row, 101
  br i1 %done, label %start, label %fail
start:
  store ptr %req, ptr %slot
  %n = load i32, ptr @active
  %total = add i32 %n, 1
  store i32 %total, ptr @active
  %conn = call ptr @c_evhttp_request_get_connection(ptr %req)
  call void @c_evhttp_connection_set_closecb(ptr %conn, ptr @closed, ptr %slot)
  %headers = call ptr @c_evhttp_request_get_output_headers(ptr %req)
  call i32 @c_evhttp_add_header(ptr %headers, ptr @header, ptr @json)
  call void @c_evhttp_send_reply_start(ptr %req, i32 200, ptr null)
  ret void
fail:
  call void @api_error(ptr %req, i32 503)
  ret void
}

define internal i1 @emit(ptr %db, ptr %stmt) {
  %index = call i32 @c_sqlite3_column_int(ptr %stmt, i32 0)
  %valid = icmp ult i32 %index, 256
  br i1 %valid, label %lookup, label %done
lookup:
  %slot = getelementptr ptr, ptr @streams, i32 %index
  %req = load ptr, ptr %slot
  %open = icmp ne ptr %req, null
  br i1 %open, label %write, label %done
write:
  %json = call ptr @c_sqlite3_column_text(ptr %stmt, i32 1)
  %bytes = call i32 @c_sqlite3_column_bytes(ptr %stmt, i32 1)
  %len = zext i32 %bytes to i64
  %buffer = call ptr @c_evbuffer_new()
  call i32 @c_evbuffer_add(ptr %buffer, ptr %json, i64 %len)
  call void @c_evhttp_send_reply_chunk(ptr %req, ptr %buffer)
  call void @c_evbuffer_free(ptr %buffer)
  br label %done
done:
  ret i1 true
}

define void @publish_changes(ptr %db) {
  %n = load i32, ptr @active
  %any = icmp ne i32 %n, 0
  br i1 %any, label %send, label %done
send:
  call i1 @run_publish(ptr %db, ptr @emit)
  br label %done
done:
  ret void
}
