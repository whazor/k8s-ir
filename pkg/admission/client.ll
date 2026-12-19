@fn = private constant [15 x i8] c"admission_post\00"
@host = private constant [5 x i8] c"Host\00"
@json = private constant [17 x i8] c"application/json\00"
@content = private constant [13 x i8] c"Content-Type\00"
@connection = private constant [11 x i8] c"Connection\00"
@close = private constant [6 x i8] c"close\00"

; Outbound calls are restricted to server-resolved Service members. The
; certificate is checked against the service DNS name and configured CA.
; Each synchronous admission decision owns a separate bounded event loop.
%Decision = type {ptr,ptr,i1}

define internal void @on_error(i32 %error, ptr %decision) {
  %timeout = call i32 @c_EVREQ_HTTP_TIMEOUT()
  %expired = icmp eq i32 %error, %timeout
  %flag = getelementptr %Decision, ptr %decision, i32 0, i32 2
  store i1 %expired, ptr %flag
  ret void
}

define i1 @admission_init(ptr %db) {
  %rc = call i32 @c_sqlite3_create_function(ptr %db, ptr @fn, i32 7, i32 1, ptr null, ptr @post, ptr null, ptr null)
  %ok = icmp eq i32 %rc, 0
  ret i1 %ok
}

define internal ptr @arg(ptr %args, i32 %index) {
  %p = getelementptr ptr, ptr %args, i32 %index
  %v = load ptr, ptr %p
  %s = call ptr @c_sqlite3_value_text(ptr %v)
  ret ptr %s
}

define internal void @free_response(ptr %body) {
  call void @c_free(ptr %body)
  ret void
}

define internal void @response(ptr %req, ptr %decision) {
  %base = load ptr, ptr %decision
  call i32 @c_event_base_loopbreak(ptr %base)
  %received = icmp ne ptr %req, null
  br i1 %received, label %check, label %done
check:
  %code = call i32 @c_evhttp_request_get_response_code(ptr %req)
  %success = icmp eq i32 %code, 200
  br i1 %success, label %body, label %done
body:
  %in = call ptr @c_evhttp_request_get_input_buffer(ptr %req)
  %size = call i64 @c_evbuffer_get_length(ptr %in)
  %data = call ptr @c_evbuffer_pullup(ptr %in, i64 -1)
  %present = icmp ne ptr %data, null
  br i1 %present, label %save, label %done
save:
  %copy = call ptr @c_strndup(ptr %data, i64 %size)
  %field = getelementptr %Decision, ptr %decision, i32 0, i32 1
  store ptr %copy, ptr %field
  br label %done
done:
  ret void
}

define internal void @post(ptr %ctx, i32 %argc, ptr %args) {
  %ip = call ptr @arg(ptr %args, i32 0)
  %p1 = getelementptr ptr, ptr %args, i32 1
  %port_arg = load ptr, ptr %p1
  %port = call i32 @c_sqlite3_value_int(ptr %port_arg)
  %name = call ptr @arg(ptr %args, i32 2)
  %path = call ptr @arg(ptr %args, i32 3)
  %pem = call ptr @arg(ptr %args, i32 4)
  %data = call ptr @arg(ptr %args, i32 5)
  %p6 = getelementptr ptr, ptr %args, i32 6
  %timeout_arg = load ptr, ptr %p6
  %timeout = call i32 @c_sqlite3_value_int(ptr %timeout_arg)
  %a = icmp ne ptr %ip, null
  %b = icmp ne ptr %pem, null
  %c = icmp ne ptr %name, null
  %d = icmp ne ptr %path, null
  %e = icmp ne ptr %data, null
  %ab = and i1 %a, %b
  %cd = and i1 %c, %d
  %abcd = and i1 %ab, %cd
  %ok = and i1 %abcd, %e
  br i1 %ok, label %parse, label %done
parse:
  %bio = call ptr @c_BIO_new_mem_buf(ptr %pem, i32 -1)
  %valid = icmp ne ptr %bio, null
  br i1 %valid, label %cert, label %done
cert:
  %root = call ptr @c_PEM_read_bio_X509(ptr %bio, ptr null, ptr null, ptr null)
  call i32 @c_BIO_free(ptr %bio)
  %parsed = icmp ne ptr %root, null
  br i1 %parsed, label %tls, label %done
tls:
  %method = call ptr @c_TLS_client_method()
  %config = call ptr @c_SSL_CTX_new(ptr %method)
  %created = icmp ne ptr %config, null
  br i1 %created, label %trust, label %drop_cert
drop_cert:
  call void @c_X509_free(ptr %root)
  ret void
trust:
  %store = call ptr @c_SSL_CTX_get_cert_store(ptr %config)
  %added = call i32 @c_X509_STORE_add_cert(ptr %store, ptr %root)
  call void @c_X509_free(ptr %root)
  %verify = call i32 @c_SSL_VERIFY_PEER()
  call void @c_SSL_CTX_set_verify(ptr %config, i32 %verify, ptr null)
  %ssl = call ptr @c_SSL_new(ptr %config)
  call void @c_SSL_CTX_free(ptr %config)
  %live = icmp ne ptr %ssl, null
  br i1 %live, label %identity, label %done
identity:
  %expected = call i32 @c_SSL_set1_host(ptr %ssl, ptr %name)
  %cmd = call i32 @c_SSL_CTRL_SET_TLSEXT_HOSTNAME()
  %kind = call i32 @c_TLSEXT_NAMETYPE_host_name()
  %type = zext i32 %kind to i64
  %sni = call i64 @c_SSL_ctrl(ptr %ssl, i32 %cmd, i64 %type, ptr %name)
  %tls_result = and i32 %added, %expected
  %trusted = icmp eq i32 %tls_result, 1
  %named = icmp eq i64 %sni, 1
  %checked = and i1 %trusted, %named
  br i1 %checked, label %loop, label %drop_tls
loop:
  %base = call ptr @c_event_base_new()
  %allocated = icmp ne ptr %base, null
  br i1 %allocated, label %socket, label %drop_tls
socket:
  %state = call i32 @c_BUFFEREVENT_SSL_CONNECTING()
  %flags = call i32 @c_BEV_OPT_CLOSE_ON_FREE()
  %bev = call ptr @c_bufferevent_openssl_socket_new(ptr %base, i32 -1, ptr %ssl, i32 %state, i32 %flags)
  %have = icmp ne ptr %bev, null
  br i1 %have, label %client, label %drop_loop
drop_loop:
  call void @c_event_base_free(ptr %base)
  br label %drop_tls
drop_tls:
  call void @c_SSL_free(ptr %ssl)
  ret void
client:
  %short = trunc i32 %port to i16
  %conn = call ptr @c_evhttp_connection_base_bufferevent_new(ptr %base, ptr null, ptr %bev, ptr %ip, i16 %short)
  %connected = icmp ne ptr %conn, null
  br i1 %connected, label %request, label %drop_socket
drop_socket:
  call void @c_bufferevent_free(ptr %bev)
  br label %cleanup
request:
  %decision = alloca %Decision
  store ptr %base, ptr %decision
  %result = getelementptr %Decision, ptr %decision, i32 0, i32 1
  %flag = getelementptr %Decision, ptr %decision, i32 0, i32 2
  store i1 false, ptr %flag
  store ptr null, ptr %result
  call void @c_evhttp_connection_set_timeout(ptr %conn, i32 %timeout)
  call void @c_evhttp_connection_set_max_body_size(ptr %conn, i64 1048576)
  %req = call ptr @c_evhttp_request_new(ptr @response, ptr %decision)
  %made = icmp ne ptr %req, null
  br i1 %made, label %headers, label %release
headers:
  call void @c_evhttp_request_set_error_cb(ptr %req, ptr @on_error)
  %h = call ptr @c_evhttp_request_get_output_headers(ptr %req)
  call i32 @c_evhttp_add_header(ptr %h, ptr @host, ptr %name)
  call i32 @c_evhttp_add_header(ptr %h, ptr @content, ptr @json)
  call i32 @c_evhttp_add_header(ptr %h, ptr @connection, ptr @close)
  %out = call ptr @c_evhttp_request_get_output_buffer(ptr %req)
  %n = call i64 @c_strlen(ptr %data)
  call i32 @c_evbuffer_add(ptr %out, ptr %data, i64 %n)
  %verb = call i32 @c_EVHTTP_REQ_POST()
  %rc = call i32 @c_evhttp_make_request(ptr %conn, ptr %req, i32 %verb, ptr %path)
  %sent = icmp eq i32 %rc, 0
  br i1 %sent, label %wait, label %release
wait:
  call i32 @c_event_base_dispatch(ptr %base)
  %body = load ptr, ptr %result
  %present = icmp ne ptr %body, null
  br i1 %present, label %deliver, label %check_timeout
check_timeout:
  %expired = load i1, ptr %flag
  br i1 %expired, label %deadline, label %release
deadline:
  call void @c_sqlite3_result_int(ptr %ctx, i32 504)
  br label %release
deliver:
  call void @c_sqlite3_result_text(ptr %ctx, ptr %body, i32 -1, ptr @free_response)
  br label %release
release:
  call void @c_evhttp_connection_free(ptr %conn)
  br label %cleanup
cleanup:
  call void @c_event_base_free(ptr %base)
  br label %done
done:
  ret void
}
