; Readiness probes share the API event loop. Only the immutable container
; ID survives submission. Results arriving after deletion update no rows.
declare i1 @run_probe_due(ptr, ptr)
@sql_probe_result = external global ptr
@timer = internal global ptr null
@base = internal global ptr null
@database = internal global ptr null
@probe_tls = internal global ptr null
@submit_name = private constant [11 x i8] c"http_probe\00"
@toggle_name = private constant [14 x i8] c"toggle_probes\00"
@tcp_name = private constant [10 x i8] c"tcp_probe\00"
@host = private constant [5 x i8] c"Host\00"

declare void @publish_changes(ptr)
declare void @refresh_services(ptr)

define internal void @tick(i32 %fd, i16 %events, ptr %db) {
  call i1 @run_probe_due(ptr %db, ptr null)
  ret void
}

define internal void @toggle(ptr %ctx, i32 %argc, ptr %args) {
  %timer = load ptr, ptr @timer
  %arg = load ptr, ptr %args
  %val = call i32 @c_sqlite3_value_int(ptr %arg)
  %idle = icmp eq i32 %val, 0
  br i1 %idle, label %remove, label %add
remove:
  call i32 @c_event_del(ptr %timer)
  ret void
add:
  %size = call i64 @c_size_timeval()
  %interval = alloca i8, i64 %size, align 16
  %sec = call ptr @c_timeval_tv_sec(ptr %interval)
  %usec = call ptr @c_timeval_tv_usec(ptr %interval)
  store i64 0, ptr %sec
  store i64 200000, ptr %usec
  call i32 @c_event_add(ptr %timer, ptr %interval)
  ret void
}

define internal void @response(ptr %req, ptr %cid) {
entry:
  %received = icmp ne ptr %req, null
  br i1 %received, label %check, label %result
check:
  %code = call i32 @c_evhttp_request_get_response_code(ptr %req)
  %range = sub i32 %code, 200
  %ok = icmp ult i32 %range, 200
  %value = zext i1 %ok to i32
  br label %result
result:
  %passed = phi i32 [0,%entry], [%value,%check]
  call void @record(ptr %cid, i32 %passed)
  ret void
}

define internal void @record(ptr %cid, i32 %passed) {
  %db = load ptr, ptr @database
  %st = load ptr, ptr @sql_probe_result
  %a = call i32 @c_sqlite3_bind_text(ptr %st, i32 1, ptr %cid, i32 -1, ptr null)
  %b = call i32 @c_sqlite3_bind_int(ptr %st, i32 2, i32 %passed)
  %rc = or i32 %a, %b
  %bound = icmp eq i32 %rc, 0
  %before = call i64 @c_sqlite3_total_changes64(ptr %db)
  br i1 %bound, label %save, label %release
save:
  %code = call i32 @c_sqlite3_step(ptr %st)
  %saved = icmp eq i32 %code, 101
  br label %release
release:
  %ok = phi i1 [false, %0], [%saved, %save]
  call i32 @c_sqlite3_reset(ptr %st)
  call i32 @c_sqlite3_clear_bindings(ptr %st)
  br i1 %ok, label %check, label %done
check:
  %after = call i64 @c_sqlite3_total_changes64(ptr %db)
  %delta = sub i64 %after, %before
  %changed = icmp ugt i64 %delta, 1
  br i1 %changed, label %notify, label %done
notify:
  call void @refresh_services(ptr %db)
  call void @publish_changes(ptr %db)
  br label %done
done:
  call void @c_free(ptr %cid)
  ret void
}

define internal void @submit(ptr %ctx, i32 %argc, ptr %args) {
  %cid_arg = load ptr, ptr %args
  %cid = call ptr @c_sqlite3_value_text(ptr %cid_arg)
  %ip_p = getelementptr ptr, ptr %args, i32 1
  %ip_arg = load ptr, ptr %ip_p
  %ip = call ptr @c_sqlite3_value_text(ptr %ip_arg)
  %port_p = getelementptr ptr, ptr %args, i32 2
  %port_arg = load ptr, ptr %port_p
  %port32 = call i32 @c_sqlite3_value_int(ptr %port_arg)
  %port = trunc i32 %port32 to i16
  %path_p = getelementptr ptr, ptr %args, i32 3
  %path_arg = load ptr, ptr %path_p
  %path = call ptr @c_sqlite3_value_text(ptr %path_arg)
  %timeout_p = getelementptr ptr, ptr %args, i32 4
  %timeout_arg = load ptr, ptr %timeout_p
  %timeout = call i32 @c_sqlite3_value_int(ptr %timeout_arg)
  %base = load ptr, ptr @base
  %tls_p = getelementptr ptr, ptr %args, i32 5
  %tls_arg = load ptr, ptr %tls_p
  %tls = call i32 @c_sqlite3_value_int(ptr %tls_arg)
  %secure = icmp ne i32 %tls, 0
  br i1 %secure, label %https, label %plain
plain:
  %http_conn = call ptr @c_evhttp_connection_base_new(ptr %base, ptr null, ptr %ip, i16 %port)
  br label %connect
https:
  ; A kubelet HTTPS probe tests the assigned Pod directly. Its TLS
  ; context is separate from the authenticated admission client.
  %cached = load ptr, ptr @probe_tls
  %missing = icmp eq ptr %cached, null
  br i1 %missing, label %configure, label %session
configure:
  %method = call ptr @c_TLS_client_method()
  %context = call ptr @c_SSL_CTX_new(ptr %method)
  store ptr %context, ptr @probe_tls
  %usable = icmp ne ptr %context, null
  br i1 %usable, label %session, label %fail
session:
  %config = load ptr, ptr @probe_tls
  %ssl = call ptr @c_SSL_new(ptr %config)
  %live = icmp ne ptr %ssl, null
  br i1 %live, label %socket, label %fail
socket:
  %state = call i32 @c_BUFFEREVENT_SSL_CONNECTING()
  %flags = call i32 @c_BEV_OPT_CLOSE_ON_FREE()
  %bev = call ptr @c_bufferevent_openssl_socket_new(ptr %base, i32 -1, ptr %ssl, i32 %state, i32 %flags)
  %have = icmp ne ptr %bev, null
  br i1 %have, label %encrypted, label %drop_ssl
drop_ssl:
  call void @c_SSL_free(ptr %ssl)
  br label %fail
encrypted:
  %https_conn = call ptr @c_evhttp_connection_base_bufferevent_new(ptr %base, ptr null, ptr %bev, ptr %ip, i16 %port)
  %made = icmp ne ptr %https_conn, null
  br i1 %made, label %connect, label %drop_socket
drop_socket:
  call void @c_bufferevent_free(ptr %bev)
  br label %fail
connect:
  %conn = phi ptr [%http_conn, %plain], [%https_conn, %encrypted]
  %connected = icmp ne ptr %conn, null
  br i1 %connected, label %request, label %fail
request:
  call void @c_evhttp_connection_set_timeout(ptr %conn, i32 %timeout)
  call void @c_evhttp_connection_set_max_body_size(ptr %conn, i64 1048576)
  %copy = call ptr @c_strndup(ptr %cid, i64 36)
  %allocated = icmp ne ptr %copy, null
  br i1 %allocated, label %prepare, label %release
prepare:
  %req = call ptr @c_evhttp_request_new(ptr @response, ptr %copy)
  %ready = icmp ne ptr %req, null
  br i1 %ready, label %send, label %release
send:
  %h = call ptr @c_evhttp_request_get_output_headers(ptr %req)
  call i32 @c_evhttp_add_header(ptr %h, ptr @host, ptr %ip)
  %verb = call i32 @c_EVHTTP_REQ_GET()
  %rc = call i32 @c_evhttp_make_request(ptr %conn, ptr %req, i32 %verb, ptr %path)
  %sent = icmp eq i32 %rc, 0
  br i1 %sent, label %pending, label %release
pending:
  call void @c_evhttp_connection_free_on_completion(ptr %conn)
  call void @c_sqlite3_result_int(ptr %ctx, i32 1)
  ret void
release:
  call void @c_evhttp_connection_free(ptr %conn)
  call void @c_free(ptr %copy)
  br label %fail
fail:
  call void @c_sqlite3_result_int(ptr %ctx, i32 0)
  ret void
}

define i1 @probes(ptr %db, ptr %loop) {
  store ptr %db, ptr @database
  store ptr %loop, ptr @base
  %persist = call i32 @c_EV_PERSIST()
  %flags = trunc i32 %persist to i16
  %event = call ptr @c_event_new(ptr %loop, i32 -1, i16 %flags, ptr @tick, ptr %db)
  store ptr %event, ptr @timer
  %a = call i32 @c_sqlite3_create_function(ptr %db, ptr @submit_name, i32 6, i32 1, ptr null, ptr @submit, ptr null, ptr null)
  %b = call i32 @c_sqlite3_create_function(ptr %db, ptr @toggle_name, i32 1, i32 1, ptr null, ptr @toggle, ptr null, ptr null)
  %c = call i32 @c_sqlite3_create_function(ptr %db, ptr @tcp_name, i32 4, i32 1, ptr null, ptr @connect_probe, ptr null, ptr null)
  %ab = or i32 %a, %b
  %rc = or i32 %ab, %c
  %ok = icmp eq i32 %rc, 0
  %allocated = icmp ne ptr %event, null
  %good = and i1 %ok, %allocated
  ret i1 %good
}

declare void @network_address(ptr, i64, i32, i32)

; A TCP check succeeds on connect, without requiring an HTTP response.
define internal void @tcp_result(ptr %bev, i16 %events, ptr %id) {
  %mask = call i32 @c_BEV_EVENT_CONNECTED()
  %bits = zext i16 %events to i32
  %result = and i32 %bits, %mask
  %ok = icmp ne i32 %result, 0
  %passed = zext i1 %ok to i32
  call void @c_bufferevent_free(ptr %bev)
  call void @record(ptr %id, i32 %passed)
  ret void
}

define internal void @connect_probe(ptr %ctx, i32 %argc, ptr %args) {
  %idarg = load ptr, ptr %args
  %id = call ptr @c_sqlite3_value_text(ptr %idarg)
  %a = getelementptr ptr, ptr %args, i32 1
  %b = getelementptr ptr, ptr %args, i32 2
  %c = getelementptr ptr, ptr %args, i32 3
  %slot_arg = load ptr, ptr %a
  %port_arg = load ptr, ptr %b
  %timeout_arg = load ptr, ptr %c
  %slot = call i32 @c_sqlite3_value_int(ptr %slot_arg)
  %p = call i32 @c_sqlite3_value_int(ptr %port_arg)
  %t = call i32 @c_sqlite3_value_int(ptr %timeout_arg)
  %timeout = zext i32 %t to i64
  %number = or i32 %slot, 170524672
  %ip = call i32 @c_htonl(i32 %number)
  %short = trunc i32 %p to i16
  %be = call i16 @c_htons(i16 %short)
  %port = zext i16 %be to i32
  %size = call i64 @c_size_sockaddr_in()
  %len = trunc i64 %size to i32
  %sa = alloca i8, i64 %size, align 16
  call void @network_address(ptr %sa, i64 %size, i32 %ip, i32 %port)
  %n = call i64 @c_size_timeval()
  %tv = alloca i8, i64 %n, align 16
  %s = call ptr @c_timeval_tv_sec(ptr %tv)
  %us = call ptr @c_timeval_tv_usec(ptr %tv)
  store i64 %timeout, ptr %s
  store i64 0, ptr %us
  %base = load ptr, ptr @base
  %flags = call i32 @c_BEV_OPT_CLOSE_ON_FREE()
  %bev = call ptr @c_bufferevent_socket_new(ptr %base, i32 -1, i32 %flags)
  %ok = icmp ne ptr %bev, null
  br i1 %ok, label %init, label %failed
init:
  %copy = call ptr @c_strndup(ptr %id, i64 36)
  %allocated = icmp ne ptr %copy, null
  br i1 %allocated, label %connect, label %release
connect:
  call void @c_bufferevent_setcb(ptr %bev, ptr null, ptr null, ptr @tcp_result, ptr %copy)
  call i32 @c_bufferevent_set_timeouts(ptr %bev, ptr %tv, ptr %tv)
  %rc = call i32 @c_bufferevent_socket_connect(ptr %bev, ptr %sa, i32 %len)
  %started = icmp eq i32 %rc, 0
  br i1 %started, label %pending, label %release
pending:
  call void @c_sqlite3_result_int(ptr %ctx, i32 1)
  ret void
release:
  call void @c_free(ptr %copy)
  call void @c_bufferevent_free(ptr %bev)
  br label %failed
failed:
  call void @c_sqlite3_result_int(ptr %ctx, i32 0)
  ret void
}
